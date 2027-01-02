class Api::V1::SystemAdmin::OrganizationOfflinePoliciesController < Api::V1::SystemAdmin::BaseController
  before_action :set_current_organization

  def show
    render json: { data: current_organization.slice(:offline_transcripts_allowed) }
  end

  def update
    allowed = request.request_parameters["offline_transcripts_allowed"]
    unless [ true, false ].include?(allowed)
      return render_validation_failed([ "オフライン保存を許可するかを指定してください。" ])
    end

    current_organization.with_lock do
      current_organization.update!(offline_transcripts_allowed: allowed)
      changes = current_organization.previous_changes.slice("offline_transcripts_allowed")
      if changes.any?
        record_operation!(
          operation_type: "organization.offline_policy_updated", target: current_organization,
          organization: current_organization, changes: changes
        )
      end
    end
    show
  end
end
