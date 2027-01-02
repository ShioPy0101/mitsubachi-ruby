class Api::V1::Admin::AiAuditEventsController < Api::V1::Admin::BaseController
  include AiTraceAudit

  def index
    response.headers["Cache-Control"] = "private, no-store"
    events = AiAuditEvent.all
    events = events.where(organization_id: params[:organization_id]) if params[:organization_id].present?
    events = events.where(event: params[:event].to_s) if params[:event].present?
    events = events.where(audio_job_id: params[:audio_job_id]) if params[:audio_job_id].present?
    records, meta = paginate(events.order(created_at: :desc, id: :desc))
    render json: { data: records.map { |event| event.audit_json(include_system_usage: true) }, meta: meta }
  end

  def show
    response.headers["Cache-Control"] = "private, no-store"
    event = AiAuditEvent.find(params[:id])
    posts = event.provider_posts
    # 送信本文には文字起こしが入る。AIリクエスト履歴の本文と同じく、見た記録を残せるときだけ返す。
    request_body = event.computation_request
    return if (posts.any? || request_body) && !record_content_access!("ai_request.content_viewed", organization_id: event.organization_id,
      metadata: { ai_audit_event_id: event.id, part: "request" })

    render json: { data: posts, **(request_body ? { computation_request: request_body } : {}) }
  end
end
