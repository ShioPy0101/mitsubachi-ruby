class Api::V1::OrganizationFeatureFlagsController < ApplicationController
  before_action :authenticate_user!
  before_action :set_current_organization

  def index
    response.headers["Cache-Control"] = "private, no-store"
    render json: { data: { flags: FeatureFlags::Evaluator.new(organization: current_organization).snapshot } }
  end
end
