class Api::V1::AiAudioJobsController < ApplicationController
  UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i

  before_action :authenticate_user!
  before_action :set_current_organization
  before_action :authorize_jobs!

  rescue_from AiMaterials::AudioSource::Unsupported, with: -> {
    render_api_error(:unsupported_audio, "MP3、WAV、FLACの音声ファイルを指定してください", status: :unsupported_media_type)
  }
  rescue_from AiMaterials::AudioSource::TooLarge, with: -> {
    render_api_error(:payload_too_large, "音声ファイルが上限を超えています", status: :content_too_large)
  }

  rescue_from AiMaterials::BrowserVad::Invalid, with: -> {
    render_api_error(:invalid_browser_vad, "発話区間または元音声の版を確認できません", status: :unprocessable_content)
  }

  rescue_from AiMaterials::ProcessingOptions::Invalid, with: -> {
    render_api_error(:invalid_audio_settings, "現在の組織で利用できる処理設定を選択してください", status: :unprocessable_content)
  }

  def create
    setting = AiSystemSetting.current
    limits = setting.limits_json
    max_sources = limits.fetch(:max_sources)
    split_limits = setting.split_settings_json.stringify_keys
    ids = params[:source_ids]
    raw_destination = params[:destination_id]
    submission = params[:submission_id]
    unless ids.is_a?(Array) && ids.length.between?(1, max_sources) && ids.all? { |id| valid_id?(id) } &&
        (raw_destination.nil? || valid_id?(raw_destination)) && submission.is_a?(String) && UUID.match?(submission)
      return render_api_error(:bad_request, "素材と保存先を指定してください", status: :bad_request)
    end
    organize = request.request_parameters["organize"] == true
    destination = current_organization.drive_items.active.directory.find(raw_destination) if raw_destination
    sources = current_organization.drive_items.active.find(ids.uniq)
    sources.each { |source| AiMaterials::AudioSource.source_path!(source) }
    policy = AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization)
    unless policy.enabled?
      return render_api_error(:forbidden, "この組織でAI素材整理を実行できません", status: :forbidden)
    end
    input = request.request_parameters["settings"] if organize
    options = AiMaterials::ProcessingOptions.for_run(policy, input)
    if input && options["gemini"] && !AiMaterials::CollectionReview.available?
      return render_api_error(:review_unavailable, "全体補正の準備ができていません", status: :service_unavailable)
    end
    lease = request.request_parameters["browser_lease"] if input
    if input && (options["transcription"] == "browser" || options["detection"] == "browser_vad")
      raise AiMaterials::ProcessingOptions::Invalid unless valid_token?(lease)
      unless AiMaterials::BrowserRun.available?
        return render_api_error(:browser_unavailable, "ブラウザ処理の準備ができていません", status: :service_unavailable)
      end
    else
      lease = nil
    end
    raise AiMaterials::ProcessingOptions::Invalid if options["routing"] && destination.nil?
    # 命名のみは元ファイルをその場で改名するだけなので、保存先を持たない。
    naming_only = options["naming_only"] == true
    raise AiMaterials::ProcessingOptions::Invalid if naming_only && destination && !options.key?("folder_mode")
    vad = request.request_parameters["browser_vad"]
    browser_vad = options["detection"] == "browser_vad"
    if (!vad.nil? && !browser_vad) || (vad.nil? && browser_vad && !organize)
      return render_api_error(:invalid_browser_vad, "組織の発話検出設定と処理結果が一致しません", status: :unprocessable_content)
    end
    results = vad.nil? ? {} : validate_browser_vad!(vad, sources, split_limits, normalize_volume: options["normalize_volume"] == true)
    jobs = current_membership.with_lock do
      scope = jobs_for_membership
      existing = scope.where(submission_id: submission).order(:source_id).to_a
      if existing.any?
        next existing if existing.map(&:source_id) == ids.uniq.sort && existing.all? { |job|
          job.processing_options && (organize && !input || job.destination_id == destination&.id) &&
            (!input || job.processing_options.except("collection_pipeline") == options) &&
            ((organize && vad.nil?) || job.browser_vad == results[job.source_id])
        }
        next nil
      end
      # 分割は推論枠を消費しないが、同じメンバーの保留ジョブで滞留しないよう上限を設ける。
      next :limited if scope.where(state: %w[queued running]).count { |job| job.browser_run_state != "ended" } + sources.size > max_sources

      # 同じユーザーの並行リクエストはこのロックで直列化し、処理中の同一素材を再登録しない。
      DriveItems::LockPlan.new(organization: current_organization).lock_audio_placement! if options.key?("folder_mode")
      if destination
        DriveItems::LockPlan.new(organization: current_organization).lock_active_parent_with_items!(destination.id, sources)
      else
        sources.sort_by(&:id).each(&:lock!)
      end
      raise AiMaterials::ProcessingOptions::Invalid if options.key?("folder_mode") && sources.any? { |source| source.parent_id != destination&.id }
      running = AiAudioJob.where(organization: current_organization, source_id: sources.map(&:id))
        .includes(ai_audio_segments: :ai_audio_analysis).to_a
      next :duplicate if running.any?(&:organizing_in_progress?)

      run_options = if organize && options["gemini"] && AiMaterials::CollectionReview.two_stage_available?
        options.merge("collection_pipeline" => "two_stage")
      else
        options
      end
      provider = current_organization.ai_usage_policy.cloud_transcription_provider
      sources.map do |source|
        job = scope.create!(source: source, destination_id: organize && !input ? source.parent_id : destination&.id,
          organization: current_organization, submission_id: submission, browser_vad: results[source.id], processing_options: run_options, split_limits: split_limits,
          cloud_transcription_provider: provider, volume_gain_db: results[source.id] && AiMaterials::BrowserVad.gain(results[source.id]))
        if lease
          AiMaterials::BrowserRun.register(job, lease)
          AiMaterials::BrowserRun.transition(job, "pause", lease) if request.request_parameters["start_paused"] == true
        end
        if organize && (options.key?("folder_mode") ? options["folder_mode"] != "none" : !naming_only)
          AiMaterials::WorkerJobs.new.prepare_folder!(job, source)
        end
        job.update!(state: "completed") if naming_only && options["transcription"] == "none"
        AiMaterials::CollectionReview.enqueue(job) if organize && options["gemini"]
        saved_vad = job.browser_vad
        AiAuditEvent.create!(organization: current_organization, actor_user: current_user,
          audio_job_id: job.id, event: "queued", operation: "split",
          details: { method: browser_vad ? "browser_vad" : "ffmpeg", source_id: source.id, segment_count: saved_vad&.fetch("segment_count") })
        job
      end
    end
    if jobs == :limited
      return render_api_error(:too_many_audio_jobs, "処理待ちの音声素材が上限に達しました", status: :too_many_requests)
    end
    return render_api_error(:already_organizing, "選択した音声には処理中の素材が含まれています", status: :conflict) if jobs == :duplicate
    return render_api_error(:conflict, "送信IDが別の操作で使用されています", status: :conflict) unless jobs

    render json: { data: jobs.map(&:status_json) }, status: :accepted
  end

  def show
    response.headers["Cache-Control"] = "private, no-store"
    render json: { data: jobs_for_membership.find(params[:id]).status_json }
  end

  def index
    submission = params[:submission_id]
    if submission.present? && !(submission.is_a?(String) && UUID.match?(submission))
      return render_api_error(:bad_request, "送信IDを指定してください", status: :bad_request)
    end

    response.headers["Cache-Control"] = "private, no-store"
    jobs = jobs_for_membership
    jobs = submission.present? ? jobs.where(submission_id: submission).order(:id) : recoverable_jobs(jobs)
    render json: { data: jobs.includes(:source, ai_audio_segments: :ai_audio_analysis).map(&:status_json) }
  end

  def retry_split
    job = jobs_for_membership.find(params[:id])
    unless job.processing_options &&
        AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization).enabled?
      return render_api_error(:forbidden, "音声素材の分割を再試行できません", status: :forbidden)
    end

    current_membership.with_lock do
      if job.reload.state_failed? && jobs_for_membership.where(state: %w[queued running]).count < AiMaterials::Limits.for_client.fetch(:max_sources)
        job.update!(state: "queued", error_code: nil)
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
      next false unless job.state_queued? && job.browser_vad_pending? && (job.naming_only? || job.output_folder_id || job.processing_options["folder_mode"] == "none") && policy.options["detection"] == "browser_vad"

      source = current_organization.drive_items.active.lock.find(job.source_id)
      next false unless source.parent_id == (job.output_folder_id || job.destination_id) || (job.naming_only? && !job.processing_options.key?("folder_mode"))

      if failed
        job.update!(state: "failed", error_code: "browser_vad_failed")
      else
        vad = AiMaterials::BrowserVad.validate!(result, source, limits: job.effective_split_limits, normalize_volume: job.normalize_volume?)
        job.update!(browser_vad: vad, volume_gain_db: AiMaterials::BrowserVad.gain(vad))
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
    unless valid_token?(token) && %w[resume pause end heartbeat].include?(action) && AiMaterials::BrowserRun.available?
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

  def recoverable_jobs(jobs)
    max_sources = AiMaterials::Limits.for_client.fetch(:max_sources)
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

  def validate_browser_vad!(payload, sources, split_limits, normalize_volume:)
    raise AiMaterials::BrowserVad::Invalid unless payload.is_a?(Hash) && payload.keys.sort == sources.map { |item| item.id.to_s }.sort

    sources.to_h do |source|
      [ source.id, AiMaterials::BrowserVad.validate!(payload.fetch(source.id.to_s), source, limits: split_limits, normalize_volume: normalize_volume) ]
    end
  end

  def authorize_jobs!
    policy = AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization)
    return if current_membership && policy.enabled?

    render_api_error(:forbidden, "音声素材の分割を実行できません", status: :forbidden)
  end

  def jobs_for_membership
    AiAudioJob.where(organization: current_organization, organization_membership: current_membership)
  end

  def valid_token?(token)
    token.is_a?(String) && UUID.match?(token)
  end

  def valid_id?(id)
    id.is_a?(Integer) && id.positive? && id <= 9_223_372_036_854_775_807
  end
end
