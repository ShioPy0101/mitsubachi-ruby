class Api::V1::SystemAdmin::AiAudioOrganizationSettingsController < Api::V1::SystemAdmin::BaseController
  before_action :set_current_organization

  rescue_from AiMaterials::ProcessingOptions::Invalid, AiMaterials::UsageBudget::InvalidLimit, with: -> {
    render_api_error(:invalid_settings, "音声処理方式または使用量上限を確認してください", status: :unprocessable_content)
  }

  def show
    render json: { data: settings_json }
  end

  def update
    options = AiMaterials::ProcessingOptions.validate!(request.request_parameters["processing_options"])
    limits = AiMaterials::UsageBudget.settings_input(params[:limits], :organization)
    current_organization.with_lock do
      record = current_organization.ai_material_tenant_setting || current_organization.build_ai_material_tenant_setting
      record.update!(limits.merge("processing_options" => options))
      changes = record.previous_changes.slice("processing_options", *limits.keys)
      if changes.any?
        AiAuditEvent.create!(organization: current_organization, actor_user: current_user,
          event: "settings_updated", operation: "tenant_settings", details: { changes: changes })
      end
    end
    show
  end

  private

  def settings_json
    {
      processing_options: AiMaterials::ProcessingOptions.for(current_organization),
      models: AiMaterials::ProcessingOptions::MODELS,
      limits: AiMaterials::UsageBudget.limits(:organization, current_organization.ai_material_tenant_setting),
      maximums: AiMaterials::UsageBudget.limits(:organization, nil)
    }
  end
end
