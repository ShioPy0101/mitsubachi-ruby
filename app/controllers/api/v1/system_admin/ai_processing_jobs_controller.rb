# AI処理履歴。元音声1つの処理（音声ジョブ）を1件として、経過と結果を調べる。
class Api::V1::SystemAdmin::AiProcessingJobsController < Api::V1::SystemAdmin::BaseController
  include ManagementPagination
  include AiTraceAudit

  FILTERS = %i[audio_job_id submission_id batch_id request_id gateway_request_id organization_id source_name processing_mode model outcome from to sort].freeze

  before_action { response.headers["Cache-Control"] = "private, no-store" }
  rescue_from AiMaterials::Tracing::JobIndex::Invalid do
    render json: { error: { code: "invalid_parameter", message: "絞り込みの値が不正です" } }, status: :unprocessable_entity
  end

  def index
    jobs, meta = paginate(AiMaterials::Tracing::JobIndex.new(params.permit(*FILTERS)).scope)
    render json: { data: AiMaterials::Tracing::JobIndex.rows(jobs), meta: meta }
  end

  def show
    return render_not_found unless (job = AiAudioJob.find_by(id: params[:id]))

    render json: { data: AiMaterials::Tracing::JobTrace.new(job).to_h }
  end

  def transcripts
    return render_not_found unless (job = AiAudioJob.find_by(id: params[:id]))
    return unless record_content_access!("ai_job.transcripts_viewed", organization_id: job.organization_id,
      metadata: { audio_job_id: job.id, page: positive_integer(params[:page], 1) })

    render json: AiMaterials::Tracing::JobTranscripts.new(job).page(positive_integer(params[:page], 1))
  end
end
