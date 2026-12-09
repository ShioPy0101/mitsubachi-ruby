class Api::V1::OrganizationAudioPreferencesController < ApplicationController
  before_action :authenticate_user!
  before_action :set_current_organization

  def show
    response.headers["Cache-Control"] = "private, no-store"
    policy = AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization)
    render json: { data: {
      enabled: policy.options.fetch("enabled"), audio_only_uploads: current_organization.audio_only_uploads?,
      ai_materials: policy.capabilities,
      audio_organizing: policy.organizing? ? policy.run_options.slice("detection", "transcription", "gemini") : nil
    } }
  end
end
