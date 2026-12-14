class Api::V1::OrganizationManagement::MembersController < Api::V1::OrganizationManagement::BaseController
  def index
    memberships = @managed_organization.organization_memberships.where(status: %i[active suspended])
                                      .includes(:user).order(:id)
    render_collection(memberships, method(:member_json))
  end

  private

  def member_json(membership)
    {
      id: membership.id, display_name: membership.user.safe_display_name,
      role: membership.role, status: membership.status, joined_at: membership.joined_at
    }
  end
end
