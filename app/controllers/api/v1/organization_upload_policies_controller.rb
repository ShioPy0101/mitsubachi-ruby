class Api::V1::OrganizationUploadPoliciesController < ApplicationController
  before_action :authenticate_user!
  before_action :set_current_organization

  def show
    response.headers["Cache-Control"] = "private, no-store"
    render json: { data: current_organization.slice(:audio_only_uploads).merge(force_mp3_uploads: current_organization.ai_usage_policy.force_mp3_uploads?) }
  end
end
