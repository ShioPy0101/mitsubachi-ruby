class Api::V1::SystemAdmin::OrganizationUploadPoliciesController < Api::V1::SystemAdmin::BaseController
  before_action :set_current_organization

  def show
    render json: { data: current_organization.slice(:audio_only_uploads) }
  end

  def update
    audio_only = request.request_parameters["audio_only_uploads"]
    unless [ true, false ].include?(audio_only)
      return render_validation_failed([ "許可するファイル形式を指定してください。" ])
    end

    current_organization.with_lock do
      current_organization.update!(audio_only_uploads: audio_only)
      changes = current_organization.previous_changes.slice("audio_only_uploads")
      if changes.any?
        record_operation!(
          operation_type: "organization.upload_policy_updated", target: current_organization,
          organization: current_organization, changes: changes
        )
      end
    end
    show
  end
end
