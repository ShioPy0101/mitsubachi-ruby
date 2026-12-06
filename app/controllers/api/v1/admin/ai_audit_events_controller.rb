class Api::V1::Admin::AiAuditEventsController < Api::V1::Admin::BaseController
  def index
    response.headers["Cache-Control"] = "private, no-store"
    events = organization_path_scope? ? AiAuditEvent.where(organization: current_organization) : AiAuditEvent.all
    events = events.where(event: params[:event].to_s) if params[:event].present?
    events = events.where(audio_job_id: params[:audio_job_id]) if params[:audio_job_id].present?
    render_collection(events.order(created_at: :desc, id: :desc), ->(event) { event.audit_json(include_system_usage: current_user.system_admin?) })
  end
end
