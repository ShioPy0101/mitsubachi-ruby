class Api::V1::AiAudioAnalysesController < ApplicationController
  include AiAudioHistoryAccess

  before_action :authenticate_user!
  before_action :set_current_organization
  before_action :load_readable_job, only: :index
  before_action :load_own_job, only: :create

  rescue_from AiMaterials::SegmentAnalyses::Rejected, with: ->(error) {
    render_api_error(:analysis_rejected, error.message, status: :unprocessable_content)
  }
  rescue_from AiMaterials::SubmissionQuota::Exceeded, with: ->(error) {
    render_api_error(:batch_submission_limit, AiMaterials::SubmissionQuota::MESSAGE, status: :too_many_requests, details: error.details)
  }
  rescue_from AiMaterials::UsageBudget::Limit, with: -> {
    render_api_error(:analysis_limit, "AI利用上限に達しました", status: :too_many_requests)
  }

  def index
    response.headers["Cache-Control"] = "private, no-store"
    options = AiMaterials::AnalysisAccess::OPERATIONS.index_with do |operation|
      operable?(@job) && AiMaterials::AnalysisAccess.allowed?(current_membership, operation) && AiMaterials::ProcessingOptions.permits?(@job, operation)
    end
    records = available_segments.order(:position).includes(:drive_item, :ai_audio_analysis)
    final_texts = AiMaterials::CollectionReview.final_texts(@job.id)
    render json: { data: records.map { |segment| segment_json(segment, final_texts[segment.id]) }, available: options }
  end

  def create
    response.headers["Cache-Control"] = "private, no-store"
    operation = params[:operation]
    unless AiMaterials::AnalysisAccess::OPERATIONS.include?(operation) && AiMaterials::AnalysisAccess.allowed?(current_membership, operation) && AiMaterials::ProcessingOptions.permits?(@job, operation)
      return render_api_error(:forbidden, "この音声解析を実行できません", status: :forbidden)
    end

    segment = available_segments.find(params[:segment_id])
    service = AiMaterials::SegmentAnalyses.new
    payload = request.request_parameters
    correction = @job.processing_options ? @job.processing_options.fetch("gemini") : payload["correct_transcription"] == true
    analysis = if operation == "browser_transcription"
      @job.with_lock do
        unless AiMaterials::BrowserRun.permitted?(@job, payload["browser_lease"])
          raise AiMaterials::SegmentAnalyses::Rejected, "ブラウザ処理の有効期限が切れました"
        end
        saved = service.save_browser(segment, payload.merge("correct_transcription" => correction))
        if payload["browser_lease"] && AiMaterials::BrowserRun.lease(@job) &&
            !@job.browser_work_pending?
          AiMaterials::BrowserRun.transition(@job, "handoff", payload["browser_lease"])
        end
        saved
      end
    else
      service.enqueue(segment, operation, correct_transcription: correction)
    end
    render json: { data: analysis.result_json }, status: analysis.active? ? :accepted : :ok
  end

  private

  def load_readable_job
    unless ai_access.viewable?
      return render_api_error(:forbidden, "この音声素材を閲覧できません", status: :forbidden)
    end

    @job = readable_jobs.where(state: "completed").find(params[:ai_audio_job_id])
  end

  # 解析の保存と予約は、始めた本人の有効な所属に限る。閲覧できるだけのジョブは対象にしない。
  def load_own_job
    unless current_membership && ai_access.enabled?
      return render_api_error(:forbidden, "この音声解析を実行できません", status: :forbidden)
    end

    @job = AiAudioJob.where(organization: current_organization, organization_membership: current_membership,
      state: "completed").find(params[:ai_audio_job_id])
  end

  def available_segments
    @job.ai_audio_segments.where(drive_item: current_organization.drive_items.active.where(item_type: :file))
  end

  def segment_json(segment, collection_transcription)
    {
      id: segment.id, drive_item_id: segment.drive_item_id, name: segment.drive_item.filename,
      start_ms: segment.start_ms, end_ms: segment.end_ms, item_start_ms: segment.item_start_ms,
      analysis: segment.ai_audio_analysis&.result_json(collection_transcription: collection_transcription)
    }
  end
end
