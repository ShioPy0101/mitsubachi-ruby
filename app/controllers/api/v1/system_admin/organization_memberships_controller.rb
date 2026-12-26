class Api::V1::SystemAdmin::OrganizationMembershipsController < Api::V1::SystemAdmin::BaseController
  include ManagementPagination

  before_action :set_organization

  def index
    memberships = @organization.organization_memberships.includes(user: :x_twitter_account).order(:id)
    render_collection(memberships, method(:membership_json))
  end

  def update
    membership = @organization.organization_memberships.find(params[:id])
    attributes = params.require(:membership).permit(:role, :status).to_h
    unless valid_attributes?(attributes)
      return render_validation_failed([ "所属ロールまたは状態が不正です。" ])
    end

    membership.with_lock do
      unless membership.active? || membership.suspended?
        return render_validation_failed([ "有効または停止中の所属を指定してください。" ])
      end

      membership.update!(attributes)
      changes = membership.saved_changes.slice("role", "status")
      if changes.present?
        record_operation!(
          operation_type: "organization.membership_updated",
          target: membership, organization: @organization, changes: changes
        )
      end
    end
    render json: { data: membership_json(membership) }
  rescue ActiveRecord::RecordInvalid => error
    render_validation_failed(error.record)
  end

  private

  def set_organization
    @organization = Organization.find(request.path_parameters.fetch(:organization_id))
  end

  def valid_attributes?(attributes)
    attributes.present? &&
      (!attributes.key?("role") || OrganizationMembership.roles.key?(attributes["role"])) &&
      (!attributes.key?("status") || %w[active suspended].include?(attributes["status"]))
  end

  def membership_json(membership)
    {
      id: membership.id, user_id: membership.user_id,
      display_name: membership.user.safe_display_name, email: membership.user.email,
      x_twitter_username: membership.user.x_twitter_account&.username,
      role: membership.role, status: membership.status, joined_at: membership.joined_at
    }
  end
end
