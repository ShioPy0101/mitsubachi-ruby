# AIリクエスト履歴。外部AIへの呼び出し1回を1件として、送信内容と応答を調べる。
class Api::V1::SystemAdmin::AiRequestsController < Api::V1::SystemAdmin::BaseController
  include ManagementPagination
  include AiTraceAudit

  FILTERS = %i[request_id gateway_request_id audio_job_id batch_id submission_id organization_id source_name operation stage model verdict from to].freeze

  before_action { response.headers["Cache-Control"] = "private, no-store" }
  rescue_from AiMaterials::Tracing::RequestIndex::Invalid do
    render json: { error: { code: "invalid_parameter", message: "絞り込みの値が不正です" } }, status: :unprocessable_entity
  end

  def index
    page = positive_integer(params[:page], 1)
    per_page = [ positive_integer(params[:per_page], DEFAULT_PER_PAGE), MAX_PER_PAGE ].min
    rows, total = AiMaterials::Tracing::RequestIndex.new(params.permit(*FILTERS)).page(number: page, per_page: per_page)
    render json: { data: AiMaterials::Tracing::RequestReport.new(rows).list,
      meta: { current_page: page, per_page: per_page, total_count: total, total_pages: [ (total.to_f / per_page).ceil, 1 ].max } }
  end

  def show
    return render_not_found unless (row = requested_row)

    render json: { data: AiMaterials::Tracing::RequestDetail.new(row).to_h }
  end

  # 段階（part）ごとの本文。数MBになり得るので、画面で開いた段階だけを読む。download=1 ではファイルとして返す。
  def content
    part = params[:part].to_s
    return render_not_found unless AiMaterials::Tracing::RequestContent::PARTS.include?(part) && (row = requested_row)

    content = AiMaterials::Tracing::RequestContent.new(row).read(part)
    return render json: { data: content } unless content[:available]

    download = params[:download] == "1"
    return unless record_content_access!(download ? "ai_request.content_downloaded" : "ai_request.content_viewed",
      organization_id: row["organization_id"], metadata: { ai_request_key: row["key"], part: part, gateway_request_id: row["gateway_request_id"], bytes: content[:bytes] })

    return render json: { data: content } unless download

    json = content[:format] == "json"
    send_data content[:content], filename: "ai-request-#{row["key"].tr(".", "-")}-#{part}.#{json ? "json" : "txt"}",
      type: json ? "application/json" : "text/plain; charset=utf-8", disposition: "attachment"
  end

  private

  def requested_row
    AiMaterials::Tracing::RequestIndex.find(params[:id])
  end
end
