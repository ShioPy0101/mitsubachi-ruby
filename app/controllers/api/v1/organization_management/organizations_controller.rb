class Api::V1::OrganizationManagement::OrganizationsController < Api::V1::OrganizationManagement::BaseController
  def show
    render json: { data: @managed_organization.slice(:id, :name, :description)
      .merge(DriveItems::StorageQuota.new(@managed_organization).usage) }
  end

  def update
    name = params.require(:organization).permit(:name).fetch(:name)
    saved = @managed_organization.with_lock do
      next false unless @managed_organization.update(name: name)

      if @managed_organization.saved_change_to_name?
        record_operation!(
          operation_type: "organization.settings_updated",
          target: @managed_organization,
          organization: @managed_organization,
          changes: { name: @managed_organization.saved_change_to_name }
        )
      end
      true
    end

    saved ? show : render_validation_failed(@managed_organization)
  end
end
