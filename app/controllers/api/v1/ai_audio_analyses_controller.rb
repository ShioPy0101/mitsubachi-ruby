class Api::V1::AiAudioAnalysesController < ApplicationController
  before_action :authenticate_user!
  before_action :set_current_organization
  before_action :load_job

  rescue_from AiMaterials::SegmentAnalyses::Rejected, with: ->(error) {
    render_api_error(:analysis_rejected, error.message, status: :unprocessable_content)
  }
  rescue_from AiMaterials::UsageBudget::Limit, with: -> {
    render_api_error(:analysis_limit, "この利用者、組織、またはシステムのAI利用上限に達しました", status: :too_many_requests)
  }

  def index
    response.headers["Cache-Control"] = "private, no-store"
    options = AiMaterials::AnalysisAccess::OPERATIONS.index_with do |operation|
      AiMaterials::AnalysisAccess.allowed?(current_membership, operation) && AiMaterials::ProcessingOptions.permits?(@job, operation)
    end
    records = available_segments.order(:position).includes(:drive_item, :ai_audio_analysis)
    final_texts = AiMaterials::CollectionReview.final_texts(@job.id)
    final_texts = AiMaterials::CollectionReview.syntax_texts(@job.id) if @job.two_stage_collection? && final_texts.empty?
    render json: { data: records.map { |segment| segment_json(segment, final_texts[segment.id]) }, available: options,
      usage: AiMaterials::UsageBudget.snapshot(organization: current_organization, membership: current_membership) }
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

  def load_job
    policy = AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization)
    unless current_membership && policy.allowed?(:analyze)
      return render_api_error(:forbidden, "この音声素材を閲覧できません", status: :forbidden)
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
      start_ms: segment.start_ms, end_ms: segment.end_ms,
      analysis: segment.ai_audio_analysis&.result_json(collection_transcription: collection_transcription)
    }
  end
end
