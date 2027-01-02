class Api::V1::AiAudioJobsController < ApplicationController
  include AiAudioSubmissionErrors
  include AiAudioHistoryAccess

  before_action :authenticate_user!
  before_action :set_current_organization
  before_action :authorize_job_view!, only: %i[index show]
  # 閲覧以外は、後から足した操作も含めて有効な所属を求める。
  before_action :authorize_jobs!, except: %i[index show]

  # ドライブ統合型の入口。方式はこの API で固定し、リクエストからは受け取らない。
  def create
    jobs = AiMaterials::StartSubmission.new(user: current_user, membership: current_membership, organization: current_organization,
      mode: "drive", input: request.request_parameters).call
    render json: { data: jobs.map(&:status_json) }, status: :accepted
  end

  def show
    response.headers["Cache-Control"] = "private, no-store"
    job = readable_jobs.find(params[:id])
    render json: { data: job.status_json.merge(history_origin(job)) }
  end

  # 既定は、画面が進捗の表示と再開に使う本人のジョブ。システム管理者は scope=organization で、組織の全員のジョブを
  # 新しい順に続きまで読める。本人の処理の進捗に他人のジョブを混ぜないよう、所属しているシステム管理者にも指定を求める。
  # 所属が無ければ本人のジョブも無いので、指定が無くても組織の全員のジョブを返す。
  def index
    submission = params[:submission_id]
    if submission.present? && !AiMaterials::StartSubmission.valid_token?(submission)
      return render_api_error(:bad_request, "送信IDを指定してください", status: :bad_request)
    end

    response.headers["Cache-Control"] = "private, no-store"
    # 送信IDは本人が始めた処理の照合に使う。一意なのはメンバーの中だけなので、全員のジョブからは探さない。
    history = organization_history? && submission.blank?
    jobs = history ? readable_jobs : jobs_for_membership
    # 2つの画面が互いの進捗を混ぜないように、方式で絞れる。指定がなければ従来どおりすべて返す。
    mode = params[:processing_mode]
    jobs = jobs.processed_by(mode) if AiUsagePolicy::PROCESSING_MODES.include?(mode)
    return render_organization_history(jobs) if history

    jobs = submission.present? ? jobs.where(submission_id: submission).order(:id) : recoverable_jobs(jobs, max_sources_for(mode))
    render json: { data: jobs.includes(*JOB_STATUS_INCLUDES).map { |job| job.status_json.merge(history_origin(job)) } }
  end

  def retry_split
    job = jobs_for_membership.find(params[:id])
    unless job.processing_options &&
        AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization).enabled?
      return render_api_error(:forbidden, "音声素材の分割を再試行できません", status: :forbidden)
    end

    current_membership.with_lock do
      if job.reload.state_failed? && jobs_for_membership.processed_by(job.processing_mode).preparing.count < max_sources_for(job.processing_mode)
        AiMaterials::SubmissionQuota.readmit!(job)
        job.update!(state: "queued", error_code: nil)
        job.await_completion_notice!
        AiAuditEvent.create!(organization: current_organization, actor_user: current_user, audio_job_id: job.id,
          event: "queued", operation: "split", details: { retry: true })
      end
    end
    render json: { data: job.status_json }, status: :accepted
  end

  def retry_transcription
    job = jobs_for_membership.find(params[:id])
    unless AiMaterials::BatchTranscription.new.retry(job)
      return render_api_error(:conflict, "この文字起こしは再試行できません", status: :conflict)
    end

    render json: { data: job.status_json }, status: :accepted
  end

  # 利用枠の回復待ちを取り消す。完了した工程と素材は残り、後から再試行で再開できる。
  def cancel_quota_wait
    job = jobs_for_membership.find(params[:id])
    if AiMaterials::QuotaWaitCancel.call(job, actor: current_user, via: "uploader").empty?
      return render_api_error(:conflict, "取り消せる利用枠の回復待ちはありません", status: :conflict)
    end

    render json: { data: job.reload.status_json }, status: :accepted
  end

  def retry_collection_review
    job = jobs_for_membership.find(params[:id])
    policy = AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization)
    unless policy.enabled? && AiMaterials::ProcessingOptions.permits?(job, "summary")
      return render_api_error(:forbidden, "全体補正を再試行できません", status: :forbidden)
    end
    unless AiMaterials::CollectionReview.retry(job)
      return render_api_error(:conflict, "この全体補正は再試行できません", status: :conflict)
    end

    render json: { data: job.status_json }, status: :accepted
  rescue AiMaterials::UsageBudget::Limit
    render_api_error(:analysis_limit, "AI利用上限に達しました", status: :too_many_requests)
  rescue AiMaterials::SegmentAnalyses::Rejected => error
    render_api_error(:analysis_rejected, error.message, status: :unprocessable_content)
  end

  def complete_browser_vad
    job = jobs_for_membership.find(params[:id])
    policy = AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization)
    unless policy.enabled?
      return render_api_error(:forbidden, "発話検出の結果を保存できません", status: :forbidden)
    end

    payload = request.request_parameters
    failed = payload["failed"] == true
    result = payload["browser_vad"]
    unless (failed && result.nil?) || (!failed && result.is_a?(Hash))
      raise AiMaterials::BrowserVad::Invalid
    end

    saved = job.with_lock do
      next false unless AiMaterials::BrowserRun.permitted?(job, payload["browser_lease"])
      next true if result && result == job.browser_vad
      next true if failed && job.state_failed? && job.error_code == "browser_vad_failed"
      next true if failed && job.browser_vad.present?
      next false unless job.state_queued? && job.browser_vad_pending? && (job.naming_only? || job.output_folder_id || job.folderless?) && policy.options["detection"] == "browser_vad"

      source = current_organization.drive_items.active.lock.find(job.source_id)
      next false unless source.parent_id == (job.output_folder_id || job.destination_id) || (job.naming_only? && !job.processing_options.key?("folder_mode"))

      if failed
        job.update!(state: "failed", error_code: "browser_vad_failed")
      else
        job.update!(browser_vad: AiMaterials::BrowserVad.validate!(result, source, limits: job.effective_split_limits))
        if job.processing_options["transcription"] != "browser" && AiMaterials::BrowserRun.lease(job)
          AiMaterials::BrowserRun.transition(job, "handoff", payload["browser_lease"])
        end
      end
      true
    end
    return render_api_error(:conflict, "このジョブには発話検出の結果を保存できません", status: :conflict) unless saved

    render json: { data: job.status_json }, status: :accepted
  end

  def browser_run
    job = jobs_for_membership.find(params[:id])
    body = request.request_parameters
    action = body["transition"]
    token = body["browser_lease"]
    unless AiMaterials::StartSubmission.valid_token?(token) && %w[resume pause end heartbeat].include?(action) && AiMaterials::BrowserRun.available?
      raise AiMaterials::ProcessingOptions::Invalid
    end

    changed = job.with_lock do
      next false unless job.browser_work_pending?
      if %w[resume heartbeat].include?(action)
        policy = AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization)
        next false unless policy.enabled? && (!job.browser_vad_pending? || policy.options["detection"] == "browser_vad")
        transcription = job.processing_options["transcription"]
        if transcription != "none"
          next false unless policy.options["transcription"] == transcription &&
            (!job.processing_options["gemini"] || policy.options["gemini"])
        end
        if body.key?("mode")
          next false unless action == "resume" && job.processing_options["transcription"] == "browser"
          new_settings = { "scope" => job.processing_options["gemini"] ? "full" : "transcription",
                           "mode" => body["mode"], "model" => body["model"] }
          options = AiMaterials::ProcessingOptions.for_run(policy, new_settings).slice("mode", "model")
        end
      end

      AiMaterials::BrowserRun.expire(job)
      AiMaterials::SubmissionQuota.readmit!(job) if action == "resume"
      current = AiMaterials::BrowserRun.lease(job)
      applied = if current.nil? && %w[resume end].include?(action)
        AiMaterials::BrowserRun.register(job, token)
        AiMaterials::BrowserRun.transition(job, "pause", token) if action == "end"
        action == "resume" || AiMaterials::BrowserRun.transition(job, "end", token)
      else
        AiMaterials::BrowserRun.transition(job, action, token)
      end
      if applied && action == "pause" && body["failure"].is_a?(Hash)
        AiMaterials::BrowserRun.record_failure(job, body["failure"])
      end
      if applied && action == "resume"
        changes = {}
        changes[:processing_options] = job.processing_options.merge(options) if options
        changes.merge!(state: "queued", error_code: nil) if job.state_failed?
        job.update!(changes) if changes.any?
        job.await_completion_notice!
        analyses = AiAudioAnalysis.where(ai_audio_segment_id: job.ai_audio_segments.select(:id))
        analyses.where(transcription_state: "queued").or(analyses.where(summary_state: "queued"))
          .update_all(updated_at: Time.current)
      end
      applied
    end
    unless changed
      return render_api_error(:conflict, "この処理を変更できません。組織の設定と他のタブの処理状況を確認してください", status: :conflict)
    end

    render json: { data: job.status_json }
  end

  private

  def organization_history?
    ai_access.views_all_members? && (current_membership.nil? || params[:scope] == "organization")
  end

  def render_organization_history(jobs)
    records, next_before = history_page(jobs.includes(*JOB_STATUS_INCLUDES))
    return if performed?

    render json: { data: records.map { |job| job.status_json.merge(started_at: job.created_at, **history_origin(job)) },
      meta: { next_before: next_before } }
  end

  def recoverable_jobs(jobs, max_sources)
    recent = jobs.order(id: :desc).limit(max_sources)
    waiting = jobs.where(id: AiAudioTranscriptionBatch.where(state: %w[queued running quota_waiting]).select(:ai_audio_job_id)).limit(max_sources)
    recent = jobs.where(id: (recent.ids + waiting.ids).uniq).order(id: :desc)
    return recent unless AiMaterials::BrowserRun.available?

    browser_jobs = jobs.joins("LEFT JOIN ai_browser_audio_runs AS run ON run.audio_job_id = ai_audio_jobs.id")
      .where(<<~SQL)
        run.state IN ('active', 'interrupted') OR (
          run.audio_job_id IS NULL AND (
            (processing_options->>'detection' = 'browser_vad' AND browser_vad IS NULL) OR
            (processing_options->>'transcription' = 'browser' AND (ai_audio_jobs.state <> 'completed' OR EXISTS (
              SELECT 1 FROM ai_audio_segments AS segment
              LEFT JOIN ai_audio_analyses AS analysis ON analysis.ai_audio_segment_id = segment.id
              WHERE segment.ai_audio_job_id = ai_audio_jobs.id
                AND analysis.transcription_state IS DISTINCT FROM 'succeeded'
            )))
          )
        )
      SQL
    pending = browser_jobs.includes(ai_audio_segments: :ai_audio_analysis).filter(&:browser_work_pending?)
    jobs.where(id: (pending + recent).uniq.map(&:id)).order(id: :desc)
  end

  def max_sources_for(mode)
    return current_organization.ai_usage_policy.batch_max_sources if mode == "batch"

    AiMaterials::Limits.for_client.fetch(:max_sources)
  end

  def authorize_job_view!
    return if ai_access.viewable?

    render_api_error(:forbidden, "音声素材の処理状況を閲覧できません", status: :forbidden)
  end

  def authorize_jobs!
    return if current_membership && ai_access.enabled?

    render_api_error(:forbidden, "音声素材の分割を実行できません", status: :forbidden)
  end

  # 操作の対象は、システム管理者でも本人が始めたジョブに限る。
  def jobs_for_membership
    AiAudioJob.where(organization: current_organization, organization_membership: current_membership)
  end
end
