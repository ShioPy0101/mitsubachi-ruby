class Api::V1::Admin::BaseController < Api::V1::SystemAdmin::BaseController
  include ManagementPagination
  before_action :set_current_organization, if: :organization_path_scope?

  rescue_from ActiveRecord::RecordInvalid, with: :render_record_invalid

  private

  def scoped_organizations
    Organization.all
  end

  def scoped_users
    return current_organization.users if organization_path_scope?

    User.all
  end

  def scoped_drive_items
    return current_organization.drive_items if organization_path_scope?

    DriveItem.all
  end

  def scoped_operation_logs
    return current_organization.operation_logs if organization_path_scope?

    OperationLog.all
  end

  def scoped_system_events
    current_organization.system_events
  end

  def scoped_drive_item_access_logs
    return current_organization.drive_item_access_logs if organization_path_scope?

    DriveItemAccessLog.all
  end

  def sort_direction
    params[:direction].to_s.downcase == "asc" ? :asc : :desc
  end

  def render_error(code, message, status, details: nil)
    error = { code: code, message: message }
    error[:details] = details if details.present?

    render json: { error: error }, status: status
  end

  def render_not_found(message = "対象が見つかりません")
    render_error(:not_found, message, :not_found)
  end

  def render_validation_error(record)
    render_error(:validation_error, "入力内容を確認してください", :unprocessable_content, details: record.errors.to_hash)
  end

  def render_record_invalid(error)
    render_validation_error(error.record)
  end

  def record_admin_operation!(operation_type:, target:, organization:, changes: {})
    record_operation!(
      operation_type: operation_type,
      target: target,
      organization: organization,
      changes: changes
    )
  end

  def record_operation!(operation_type:, target: nil, organization: current_organization, result: "success", changes: {}, metadata: {})
    OperationLogs::Recorder.record!(
      operation_type: operation_type,
      actor_user: current_user,
      organization: organization,
      target: target,
      result: result,
      changes: changes,
      metadata: metadata,
      request: request
    )
  end

  def sanitize_operation_changes(changes)
    changes.deep_stringify_keys.except(
      "encrypted_password",
      "password",
      "reset_password_token",
      "remember_created_at"
    )
  end
end
