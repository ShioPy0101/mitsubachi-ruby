class Api::V1::Admin::AiMaterialTenantSettingsController < Api::V1::Admin::BaseController
  before_action :require_provision!
  before_action :require_system_admin_for_limits!, only: :update

  rescue_from AiMaterials::UsageBudget::InvalidLimit, with: -> {
    render_api_error(:invalid_limit, "使用量上限はシステム上限以内で指定してください", status: :unprocessable_content)
  }

  def show
    render json: { data: serialize(current_organization.ai_material_tenant_setting) }
  end

  def update
    values = AiMaterials::UsageBudget.settings_input(params[:limits], :organization)
    if params.key?(:analysis_paused)
      unless [ true, false ].include?(params[:analysis_paused])
        return render_api_error(:bad_request, "解析の一時停止には真偽値を指定してください", status: :bad_request)
      end
      values["analysis_paused"] = params[:analysis_paused]
    end

    record = current_organization.with_lock do
      settings = current_organization.ai_material_tenant_setting || current_organization.build_ai_material_tenant_setting
      settings.update!(values)
      changes = settings.previous_changes.slice(*values.keys)
      if changes.any?
        AiAuditEvent.create!(organization: current_organization, actor_user: current_user,
          event: "settings_updated", operation: "tenant_settings", details: { target_id: current_organization.id, changes: changes })
      end
      settings
    end
    render json: { data: serialize(record) }
  end

  private

  def require_system_admin_for_limits!
    return if current_user.system_admin? || (params[:limits].nil? && !params.key?(:analysis_paused))

    render_api_error(:forbidden, "組織のAI設定を変更できるのはシステム管理者のみです", status: :forbidden)
  end

  def require_provision!
    return if FeatureFlags::Evaluator.new(organization: current_organization).enabled?("ai_material_management")

    render_api_error(:forbidden, "組織にAI素材管理が提供されていません", status: :forbidden)
  end

  def serialize(settings)
    {
      analysis_paused: settings&.analysis_paused? || false,
      limits: AiMaterials::UsageBudget.limits(:organization, settings),
      maximums: AiMaterials::UsageBudget.limits(:organization, nil),
      usage: AiMaterials::UsageBudget.snapshot(organization: current_organization, membership: current_membership)
    }
  end
end
