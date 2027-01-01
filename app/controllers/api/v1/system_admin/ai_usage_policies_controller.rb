# AI利用ポリシーの一覧・作成・編集・削除・標準の指定と、組織の所属の変更。
# 変更はすべて ai_audit_events に残す（ポリシー自体の変更は組織を持たない行）。
class Api::V1::SystemAdmin::AiUsagePoliciesController < Api::V1::SystemAdmin::BaseController
  BOOLEAN_FIELDS = %w[ai_enabled drive_processing_enabled batch_processing_enabled cloud_correction proper_noun_correction auto_tagging usage_limits_enabled force_mp3_uploads].freeze
  # 作成時に省略できる項目。省略すると DB の既定値（ドライブ統合型だけ有効）になる。
  OPTIONAL_FIELDS = %w[drive_processing_enabled batch_processing_enabled proper_noun_correction auto_tagging usage_limits_enabled force_mp3_uploads].freeze
  AUDIT_OPERATION = "ai_usage_policy"

  class InvalidInput < StandardError; end

  rescue_from InvalidInput, AiMaterials::UsageBudget::InvalidLimit, AiMaterials::ProcessingOptions::Invalid, with: -> {
    render_api_error(:invalid_policy, "ポリシーの設定を確認してください", status: :unprocessable_content)
  }
  rescue_from ActiveRecord::StaleObjectError, with: -> {
    render_api_error(:stale_policy, "ほかの管理者が先に変更しました。再読み込みしてください", status: :conflict)
  }

  before_action :set_policy, only: %i[update destroy make_default]

  def index
    response.headers["Cache-Control"] = "private, no-store"
    counts = Organization.group(:ai_usage_policy_id).count
    policies = AiUsagePolicy.order(:id).map { |policy| policy_json(policy, counts.fetch(policy.id, 0)) }
    organizations = Organization.order(:id).pluck(:id, :name, :ai_usage_policy_id).map do |id, name, policy_id|
      { id: id, name: name, ai_usage_policy_id: policy_id }
    end
    render json: { data: policies, organizations: organizations, maximums: AiMaterials::UsageBudget::MAXIMUMS.merge(storage_limit_bytes: AiUsagePolicy::MAXIMUM_STORAGE_LIMIT_BYTES),
      # 画面が既定値や範囲を持たなくて済むように、正であるサーバーの値を渡す。
      batch_setting_defaults: AiUsagePolicy.batch_setting_defaults,
      batch_setting_ranges: AiUsagePolicy::BATCH_SETTING_RANGES.transform_values { |range| { minimum: range.min, maximum: range.max } } }
  end

  def create
    policy = AiUsagePolicy.new(policy_attributes(required: true))
    return render_invalid(policy) unless policy.save

    audit!("policy_created", policy_id: policy.id, attributes: policy.summary_json.except(:lock_version))
    render json: { data: policy_json(policy, 0) }, status: :created
  end

  def update
    attributes = policy_attributes(required: false)
    lock_version = request.request_parameters["lock_version"]
    raise InvalidInput unless lock_version.is_a?(Integer)

    before = @policy.enforced_limits
    @policy.assign_attributes(attributes.merge(lock_version: lock_version))
    changes = @policy.changes.except("lock_version")
    AiUsagePolicy.transaction do
      raise ActiveRecord::Rollback unless @policy.save

      details = { policy_id: @policy.id, changes: changes }
      # 上限を緩めたら、テナントの利用枠で待っている処理だけをすぐ再評価する。
      if AiMaterials::AllocationWaits.relaxed?(before, @policy.enforced_limits)
        details[:woken] = AiMaterials::AllocationWaits.wake!(@policy.organizations.pluck(:id))
      end
      audit!("policy_updated", details) if changes.any?
    end
    return render_invalid(@policy) if @policy.errors.any? || @policy.changed?
    render json: { data: policy_json(@policy, @policy.organizations.count) }
  end

  def destroy
    return render_invalid(@policy) unless @policy.destroy

    audit!("policy_deleted", policy_id: @policy.id, attributes: @policy.summary_json.except(:lock_version))
    head :no_content
  end

  def make_default
    previous = AiUsagePolicy.find_by(default_policy: true)
    @policy.make_default!
    audit!("policy_default_changed", policy_id: @policy.id, previous_policy_id: previous&.id)
    render json: { data: policy_json(@policy, @policy.organizations.count) }
  end

  # 1件でも複数件でも同じ API で、組織の所属ポリシーを変える。
  def assign
    body = request.request_parameters
    ids = body["organization_ids"]
    unless ids.is_a?(Array) && ids.any? && ids.size <= 1_000 && ids.all?(Integer) && body["ai_usage_policy_id"].is_a?(Integer)
      raise InvalidInput
    end

    policy = AiUsagePolicy.find_by(id: body["ai_usage_policy_id"])
    return render_not_found unless policy

    organizations = Organization.where(id: ids.uniq).order(:id).lock.to_a
    return render_not_found unless organizations.size == ids.uniq.size

    Organization.transaction do
      organizations.each do |organization|
        previous = organization.ai_usage_policy_id
        next if previous == policy.id

        before = organization.ai_usage_policy.enforced_limits
        organization.update!(ai_usage_policy: policy)
        details = { previous_policy_id: previous, ai_usage_policy_id: policy.id }
        if AiMaterials::AllocationWaits.relaxed?(before, policy.enforced_limits)
          details[:woken] = AiMaterials::AllocationWaits.wake!([ organization.id ])
        end
        AiAuditEvent.create!(organization: organization, actor_user: current_user, event: "policy_assigned",
          operation: AUDIT_OPERATION, details: details)
      end
    end
    render json: { data: organizations.map { |organization| { id: organization.id, ai_usage_policy_id: organization.ai_usage_policy_id } } }
  end

  private

  def set_policy
    @policy = AiUsagePolicy.find_by(id: params[:id])
    render_not_found unless @policy
  end

  def policy_attributes(required:)
    body = request.request_parameters
    attributes = {}
    if body.key?("name") || required
      raise InvalidInput unless body["name"].is_a?(String)

      attributes[:name] = body["name"].strip
    end
    BOOLEAN_FIELDS.each do |field|
      next unless body.key?(field) || (required && OPTIONAL_FIELDS.exclude?(field))
      raise InvalidInput unless [ true, false ].include?(body[field])

      attributes[field.to_sym] = body[field]
    end
    if body.key?("transcription_method") || required
      raise InvalidInput unless AiUsagePolicy::TRANSCRIPTION_METHODS.include?(body["transcription_method"])

      attributes[:transcription_method] = body["transcription_method"]
    end
    if body.key?("limits")
      attributes.merge!(AiMaterials::UsageBudget.settings_input(body["limits"]).transform_keys(&:to_sym))
    end
    # NULL は無制限、0 は保存不可。
    if body.key?("storage_limit_bytes")
      limit = body["storage_limit_bytes"]
      raise InvalidInput unless limit.nil? || limit.is_a?(Integer)

      attributes[:storage_limit_bytes] = limit
    end
    if body.key?("batch_settings")
      settings = body["batch_settings"]
      unless settings.is_a?(Hash) && (settings.keys - AiUsagePolicy::BATCH_SETTING_RANGES.keys).empty? && settings.values.all?(Integer)
        raise InvalidInput
      end

      attributes.merge!(settings.transform_keys { |setting| :"batch_#{setting}" })
    end
    if body.key?("audio_split_settings")
      settings = body["audio_split_settings"]
      raise InvalidInput unless settings.is_a?(Hash)

      current = @policy&.audio_split_settings || AiMaterials::ProcessingOptions::SPLIT_DEFAULTS
      attributes[:audio_split_settings] = AiMaterials::ProcessingOptions.validate_split_settings!(current.merge(settings))
    end
    attributes
  end

  def policy_json(policy, organization_count)
    policy.summary_json.merge(organization_count: organization_count)
  end

  def audit!(event, details)
    AiAuditEvent.create!(actor_user: current_user, event: event, operation: AUDIT_OPERATION, details: details)
  end

  def render_invalid(policy)
    render_api_error(:invalid_policy, policy.error_messages.first || "ポリシーを保存できません",
      status: :unprocessable_content, details: { errors: policy.error_messages })
  end
end
