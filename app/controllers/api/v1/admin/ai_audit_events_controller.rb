class Api::V1::Admin::AiAuditEventsController < Api::V1::Admin::BaseController
  def index
    response.headers["Cache-Control"] = "private, no-store"
    events = AiAuditEvent.all
    events = events.where(organization_id: params[:organization_id]) if params[:organization_id].present?
    events = events.where(event: params[:event].to_s) if params[:event].present?
    events = events.where(audio_job_id: params[:audio_job_id]) if params[:audio_job_id].present?
    records, meta = paginate(events.order(created_at: :desc, id: :desc))
    render json: { data: records.map(&:audit_json), meta: meta }
  end
end
