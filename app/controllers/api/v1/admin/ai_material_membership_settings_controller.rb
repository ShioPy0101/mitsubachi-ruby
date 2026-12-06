class Api::V1::Admin::AiMaterialMembershipSettingsController < Api::V1::Admin::BaseController
  FIELD_FLAGS = {
    enabled: "ai_material_management", can_upload: "audio_material_upload",
    can_split: "audio_auto_split", can_analyze: "audio_transcription"
  }.freeze
  before_action :require_ai_provision!

  rescue_from AiMaterials::UsageBudget::InvalidLimit, with: -> {
    render_api_error(:invalid_limit, "使用量上限はシステム上限以内で指定してください", status: :unprocessable_content)
  }

  def show
    settings = membership.ai_material_membership_setting
    render json: { data: serialize(settings) }
  end

  def update
    values = FIELD_FLAGS.keys.index_with { |key| params[key] }.select { |key, _| params.key?(key) }
    unless values.values.all? { |value| [ true, false ].include?(value) }
      return render_api_error(:bad_request, "利用権限には真偽値を指定してください", status: :bad_request)
    end
    unless values.none? { |key, enabled| enabled && !@flags[FIELD_FLAGS.fetch(key)] }
      return render_api_error(:forbidden, "組織に提供されていない機能は許可できません", status: :forbidden)
    end

    limits = AiMaterials::UsageBudget.settings_input(params[:limits], :membership)
    if limits.any? { |key, value| value && value > membership_maximums.fetch(key) }
      raise AiMaterials::UsageBudget::InvalidLimit
    end
    result = membership.with_lock do
      settings = membership.ai_material_membership_setting || membership.build_ai_material_membership_setting
      settings.update!(values.merge(limits.symbolize_keys))
      changes = settings.previous_changes.slice(*FIELD_FLAGS.keys.map(&:to_s), *limits.keys)
      if changes.any?
        AiAuditEvent.create!(organization: current_organization, actor_user: current_user,
          event: "settings_updated", operation: "membership_settings", details: { target_id: membership.id, changes: changes })
      end
      serialize(settings)
    end
    render json: { data: result }
  end

  private

  def require_ai_provision!
    @flags = FeatureFlags::Evaluator.new(organization: current_organization).snapshot(FIELD_FLAGS.values)
    return if @flags["ai_material_management"]

    render_api_error(:forbidden, "組織にAI素材管理が提供されていません", status: :forbidden)
  end

  def membership
    @membership ||= current_organization.organization_memberships.active.find_by!(user_id: params[:user_id])
  end

  def membership_maximums
    tenant = AiMaterials::UsageBudget.limits(:organization, current_organization.ai_material_tenant_setting)
    AiMaterials::UsageBudget.limits(:membership, nil).to_h { |key, limit| [ key, [ limit, tenant.fetch(key) ].min ] }
  end

  def serialize(settings)
    {
      permissions: FIELD_FLAGS.keys.index_with { |field| settings&.public_send(field) || false },
      available: FIELD_FLAGS.transform_values { |flag| @flags.fetch(flag, false) },
      limits: AiMaterials::UsageBudget.limits(:membership, settings),
      maximums: membership_maximums,
      usage: AiMaterials::UsageBudget.snapshot(organization: current_organization, membership: membership)
    }
  end
end
