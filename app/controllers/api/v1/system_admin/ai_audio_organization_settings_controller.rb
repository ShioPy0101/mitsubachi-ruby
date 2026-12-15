class Api::V1::SystemAdmin::AiAudioOrganizationSettingsController < Api::V1::SystemAdmin::BaseController
  before_action :set_current_organization

  rescue_from AiMaterials::ProcessingOptions::Invalid, AiMaterials::UsageBudget::InvalidLimit, with: -> {
    render_api_error(:invalid_settings, "音声処理方式または使用量上限を確認してください", status: :unprocessable_content)
  }

  def show
    render json: { data: settings_json }
  end

  def update
    body = request.request_parameters
    options = body["processing_options"]
    if body.key?("processing_options") && !options.is_a?(Hash)
      raise AiMaterials::ProcessingOptions::Invalid
    end
    allowed = body["materials_allowed"]
    raise AiMaterials::ProcessingOptions::Invalid if body.key?("materials_allowed") && ![ true, false ].include?(allowed)

    provider = body["cloud_transcription_provider"]
    if body.key?("cloud_transcription_provider") && !%w[whisper gemini_transcribe].include?(provider)
      raise AiMaterials::ProcessingOptions::Invalid
    end

    # 既存の Front からの更新を段階的なデプロイ中も受け付ける。
    audio_only = body["audio_only_uploads"]
    raise AiMaterials::ProcessingOptions::Invalid if body.key?("audio_only_uploads") && ![ true, false ].include?(audio_only)
    settings = AiMaterials::UsageBudget.settings_input(params[:limits])
    settings["cloud_transcription_provider"] = provider if provider
    if body.key?("analysis_paused")
      raise AiMaterials::ProcessingOptions::Invalid unless [ true, false ].include?(body["analysis_paused"])

      settings["analysis_paused"] = body["analysis_paused"]
    end
    current_organization.with_lock do
      changes = {}
      if options || settings.any? || !allowed.nil?
        if options
          current = AiMaterials::ProcessingOptions.for(current_organization)
          options = AiMaterials::ProcessingOptions.validate!(current.merge(options))
        end
        record = current_organization.ai_material_tenant_setting || current_organization.build_ai_material_tenant_setting
        previously_allowed = record.materials_allowed?
        record.assign_attributes(options ? settings.merge("processing_options" => options) : settings)
        record.materials_allowed = allowed unless allowed.nil?
        record.save!
        changes.merge!(record.previous_changes.slice("processing_options", "analysis_paused", *settings.keys))
        if record.materials_allowed? != previously_allowed
          changes["materials_allowed"] = [ previously_allowed, record.materials_allowed? ]
        end
      end
      unless audio_only.nil?
        current_organization.update!(audio_only_uploads: audio_only)
        changes.merge!(current_organization.previous_changes.slice("audio_only_uploads"))
      end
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
      materials_allowed: current_organization.ai_material_tenant_setting&.materials_allowed? || false,
      analysis_paused: current_organization.ai_material_tenant_setting&.analysis_paused? || false,
      audio_only_uploads: current_organization.audio_only_uploads?,
      cloud_transcription_provider: current_organization.ai_material_tenant_setting&.cloud_transcription_provider || "whisper",
      processing_options: AiMaterials::ProcessingOptions.for(current_organization),
      models: AiMaterials::ProcessingOptions::MODELS,
      limits: AiMaterials::UsageBudget.limits(current_organization.ai_material_tenant_setting),
      maximums: AiMaterials::UsageBudget::MAXIMUMS
    }
  end
end
