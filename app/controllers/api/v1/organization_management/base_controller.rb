class Api::V1::OrganizationManagement::BaseController < ApplicationController
  include ManagementPagination

  before_action :authenticate_user!
  before_action :authorize_managed_organization!

  rescue_from ActiveRecord::RecordNotFound do
    render_not_found
  end

  private

  def managed_memberships
    current_user.organization_memberships.active.organization_admin
  end

  def authorize_managed_organization!
    organization_id = request.path_parameters.fetch(:organization_id)
    if current_user.system_admin?
      @managed_organization = Organization.find(organization_id)
      return
    end

    # 管理対象は URL と有効な管理者所属から解決し、Drive の選択状態と他組織の存在を公開しない。
    membership = managed_memberships.includes(:organization).find_by!(organization_id: organization_id)
    @managed_organization = membership.organization
  end
end
