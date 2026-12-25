class Api::V1::OrganizationStorageUsagesController < ApplicationController
  before_action :authenticate_user!
  before_action :set_current_organization

  def show
    response.headers["Cache-Control"] = "private, no-store"
    render json: { data: DriveItems::StorageQuota.new(current_organization).usage }
  end
end
