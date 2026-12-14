class Api::V1::OrganizationAudioPreferencesController < ApplicationController
  before_action :authenticate_user!
  before_action :set_current_organization

  def show
    response.headers["Cache-Control"] = "private, no-store"
    policy = AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization)
    enabled = policy.enabled?
    render json: { data: {
      enabled: enabled, audio_only_uploads: current_organization.audio_only_uploads?,
      # 旧 Front はこのフィールドを参照するため、移行期間中は組織の可否から生成する。
      ai_materials: { view: enabled, upload: enabled, split: enabled, analyze: enabled, search: false },
      audio_organizing: enabled ? policy.options.slice("detection", "transcription", "gemini") : nil
    } }
  end
end
