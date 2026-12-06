class Api::V1::SystemAdmin::FeatureFlagsController < Api::V1::SystemAdmin::BaseController
  rescue_from ActiveRecord::RecordInvalid, with: ->(error) { render_validation_failed(error.record) }
  rescue_from ActiveRecord::RecordNotUnique, with: -> { render_api_error(:conflict, "同じキーの機能が存在します", status: :conflict) }
  rescue_from ActionController::BadRequest, with: -> { render_api_error(:bad_request, "設定値が無効です", status: :bad_request) }

  def index
    render json: { data: FeatureFlag.order(:key).map { |flag| serialize(flag) } }
  end

  def create
    flag = FeatureFlag.new(key: params[:key], **definition_attributes)
    FeatureFlag.transaction do
      flag.save!
      audit!(flag, "feature_flag.created", flag.previous_changes.slice("key", "default_enabled", "emergency_disabled"))
    end
    render json: { data: serialize(flag) }, status: :created
  end

  def update
    flag = find_flag
    flag.with_lock do
      flag.update!(definition_attributes)
      changes = flag.previous_changes.slice("default_enabled", "emergency_disabled")
      audit!(flag, "feature_flag.updated", changes) if changes.any?
    end
    render json: { data: serialize(flag) }
  end

  def organization_index
    organization = find_organization
    overrides = organization.organization_feature_flags.pluck(:feature_flag_id, :enabled).to_h
    render json: {
      data: FeatureFlag.order(:key).map { |flag| serialize(flag).merge(override: overrides[flag.id]) }
    }
  end

  def organization_update
    organization = find_organization
    flag = find_flag
    enabled = params.fetch(:enabled) { raise ActionController::BadRequest }
    raise ActionController::BadRequest unless enabled.nil? || [ true, false ].include?(enabled)

    flag.with_lock do
      override = organization.organization_feature_flags.find_or_initialize_by(feature_flag: flag)
      before = override.enabled
      if enabled.nil?
        override.destroy! if override.persisted?
      else
        override.update!(enabled: enabled)
      end
      if before != enabled
        audit!(flag, "feature_flag.organization_updated", { enabled: [ before, enabled ] }, organization: organization)
      end
    end
    render json: { data: serialize(flag).merge(override: enabled) }
  end

  private

  def definition_attributes
    %i[default_enabled emergency_disabled].each_with_object({}) do |name, attributes|
      next unless params.key?(name)

      value = params[name]
      raise ActionController::BadRequest unless [ true, false ].include?(value)

      attributes[name] = value
    end
  end

  def find_flag
    FeatureFlag.find_by!(key: params[:key])
  end

  def find_organization
    Organization.find(params[:organization_id])
  end

  def serialize(flag)
    flag.slice(:key, :default_enabled, :emergency_disabled)
  end

  def audit!(flag, operation, changes, organization: nil)
    if AiAuditEvent::FEATURES.include?(flag.key)
      return AiAuditEvent.create!(organization: organization, actor_user: current_user,
        event: operation.delete_prefix("feature_flag."), operation: "feature_flag",
        details: { feature_key: flag.key, changes: changes })
    end

    log = record_operation!(
      operation_type: operation, target: flag, organization: organization,
      changes: changes, metadata: { feature_key: flag.key }
    )
    # 監査ログを記録できなければ、提供範囲の更新も取り消す。
    raise "Feature Flag audit log could not be saved" unless log
  end
end
