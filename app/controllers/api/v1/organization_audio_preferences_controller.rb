class Api::V1::OrganizationAudioPreferencesController < ApplicationController
  before_action :authenticate_user!
  before_action :set_current_organization

  def show
    response.headers["Cache-Control"] = "private, no-store"
    policy = AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization)
    enabled = policy.enabled?
    render json: { data: {
      enabled: enabled, audio_only_uploads: current_organization.audio_only_uploads?,
      audio_organizing: enabled ? policy.options.slice("detection", "transcription", "gemini") : nil,
      # 入力の確認と案内のための値。最終的な判定は各 API が行う。
      limits: enabled ? AiMaterials::Limits.for_client : nil
    } }
  end
end
