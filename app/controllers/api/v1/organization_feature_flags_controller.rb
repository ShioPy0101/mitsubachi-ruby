class Api::V1::OrganizationFeatureFlagsController < ApplicationController
  before_action :authenticate_user!
  before_action :set_current_organization

  def index
    response.headers["Cache-Control"] = "private, no-store"
    policy = AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization)
    processing = AiMaterials::ProcessingOptions.for(current_organization)
    can_organize = current_membership && policy.allowed?(:split) &&
      (processing["transcription"] == "none" || policy.allowed?(:analyze)) &&
      AiMaterials::ProcessingOptions.available?(current_organization, processing)
    render json: { data: {
      flags: FeatureFlags::Evaluator.new(organization: current_organization).snapshot,
      ai_materials: policy.capabilities,
      audio_organizing: can_organize ? processing.slice("detection", "transcription", "gemini") : nil
    } }
  end
end
