class Api::V1::Admin::AiAuditEventsController < Api::V1::Admin::BaseController
  def index
    response.headers["Cache-Control"] = "private, no-store"
    events = scoped_audit_events
    events = events.where(event: params[:event].to_s) if params[:event].present?
    events = events.where(audio_job_id: params[:audio_job_id]) if params[:audio_job_id].present?
    records, meta = paginate(events.order(created_at: :desc, id: :desc))
    if !organization_path_scope? && system_admin? && AiDevkitGatewaySetting.available?
      meta[:devkit_gateway_settings] = true
    end
    render json: { data: records.map { |event| event.audit_json(include_system_usage: system_admin?) }, meta: meta }
  end

  def show
    response.headers["Cache-Control"] = "private, no-store"
    render json: { data: scoped_audit_events.find(params[:id]).provider_posts }
  end

  private

  def scoped_audit_events
    return AiAuditEvent.where(organization: current_organization) if organization_path_scope?
    return AiAuditEvent.all if system_admin?

    AiAuditEvent.where(organization_id: administrable_organization_ids)
  end
end
