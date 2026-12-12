class Api::V1::SystemAdmin::AiAudioOrganizationSettingsController < Api::V1::SystemAdmin::BaseController
  before_action :set_current_organization

  rescue_from AiMaterials::ProcessingOptions::Invalid, with: -> {
    render_api_error(:invalid_settings, "音声分割設定を確認してください", status: :unprocessable_content)
  }

  def show
    render json: { data: { processing_options: AiMaterials::ProcessingOptions.for(current_organization) } }
  end

  def update
    options = AiMaterials::ProcessingOptions.validate!(request.request_parameters["processing_options"])
    current_organization.with_lock do
      record = current_organization.ai_material_tenant_setting || current_organization.build_ai_material_tenant_setting
      record.update!(processing_options: options)
      changes = record.previous_changes.slice("processing_options")
      if changes.any?
        AiAuditEvent.create!(organization: current_organization, actor_user: current_user,
          event: "settings_updated", operation: "tenant_settings", details: { changes: changes })
      end
    end
    show
  end
end
