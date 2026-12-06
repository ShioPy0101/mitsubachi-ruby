class Api::V1::OrganizationFeatureFlagsController < ApplicationController
  before_action :authenticate_user!
  before_action :set_current_organization

  def index
    response.headers["Cache-Control"] = "private, no-store"
    policy = AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization)
    render json: { data: {
      flags: FeatureFlags::Evaluator.new(organization: current_organization).snapshot,
      ai_materials: policy.capabilities
    } }
  end
end
