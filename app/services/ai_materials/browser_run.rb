module AiMaterials
  module BrowserRun
    TABLE = "ai_browser_audio_runs"
    FAILURE_STAGES = %w[worker adapter model inference vad audio segments save lease].freeze
    FAILURE_CODES = %w[
      worker_error message_error no_progress deadline model_error inference_error invalid_output
      audio_error request_failed incomplete_segments lease_rejected
    ].freeze
    ATTEMPT_MODELS = {
      "webgpu-turbo" => "onnx-community/whisper-large-v3-turbo",
      "webgpu-base" => "onnx-community/whisper-base", "wasm" => "onnx-community/whisper-base",
      "webgpu-tiny" => "onnx-community/whisper-tiny", "wasm-tiny" => "onnx-community/whisper-tiny"
    }.freeze

    def self.available?
      ApplicationRecord.connection.data_source_exists?(TABLE)
    end

    def self.register(job, token)
      connection = ApplicationRecord.connection
      connection.execute(<<~SQL)
        INSERT INTO #{TABLE} (audio_job_id, state, lease_token, expires_at)
        VALUES (#{job.id}, 'active', #{connection.quote(token)}, now() + interval '90 seconds')
        ON CONFLICT DO NOTHING
      SQL
    end

    def self.lease(job)
      return unless available?

      ApplicationRecord.connection.select_one(<<~SQL)
        SELECT CASE WHEN state = 'active' AND expires_at <= now() THEN 'interrupted' ELSE state END AS state,
               lease_token::text
        FROM #{TABLE} WHERE audio_job_id = #{job.id}
      SQL
    end

    def self.permitted?(job, token)
      current = lease(job)
      return true unless current

      current["state"] == "active" && current["lease_token"] == token
    end

    def self.record_failure(job, failure)
      stage = failure["stage"] if FAILURE_STAGES.include?(failure["stage"])
      reason = failure["code"] if FAILURE_CODES.include?(failure["code"])
      attempt = failure["attempt"] if ATTEMPT_MODELS.key?(failure["attempt"])
      segment_id = failure["segment_id"]
      segment = job.ai_audio_segments.find_by(id: segment_id) if segment_id.is_a?(Integer)
      record_stopped(job, "failed", stage: stage || "browser", reason: reason || "browser_error",
        attempt: attempt, segment: segment)
    end

    def self.expire_stale!
      return unless available?

      AiAudioJob.transaction do
        AiAudioJob.joins("JOIN #{TABLE} AS browser_run ON browser_run.audio_job_id = ai_audio_jobs.id")
          .where("browser_run.state = 'active' AND browser_run.expires_at <= now()")
          .order(:id).limit(20).lock("FOR UPDATE OF ai_audio_jobs SKIP LOCKED").each { |job| expire(job) }
      end
    end

    # 呼び出し元がジョブをロックし、中断の確定と監査イベントを同じトランザクションで保存する。
    def self.expire(job)
      changed = ApplicationRecord.connection.exec_query(<<~SQL).any?
        UPDATE #{TABLE}
        SET state = 'interrupted', lease_token = NULL, expires_at = NULL
        WHERE audio_job_id = #{job.id} AND state = 'active' AND expires_at <= now()
        RETURNING audio_job_id
      SQL
      return unless changed && job.browser_work_pending?

      stage = if job.browser_vad_pending?
        "vad"
      elsif job.state_completed?
        "transcription"
      else
        "split"
      end
      record_stopped(job, "interrupted", stage: stage, reason: "browser_lease_expired")
    end

    def self.record_stopped(job, event, stage:, reason:, attempt: nil, segment: nil)
      configured_mode = job.processing_options&.fetch("mode", nil)
      mode = if attempt
        attempt.start_with?("webgpu") ? "fast" : "standard"
      elsif stage == "vad" || !%w[fast standard].include?(configured_mode)
        "browser"
      else
        configured_mode
      end
      AiAuditEvent.create!(
        organization_id: job.organization_id, actor_user_id: job.organization_membership.user_id,
        audio_job_id: job.id, event: event, operation: %w[vad split].include?(stage) ? "split" : "browser_transcription",
        details: {
          source_id: job.source_id, segment_id: segment&.id, segment_number: segment&.position,
          drive_item_id: segment&.drive_item_id, stage: stage, reason: reason, execution_mode: mode,
          configured_mode: configured_mode, attempt: attempt,
          model: stage == "vad" ? "silero-vad-legacy" : ATTEMPT_MODELS[attempt] || job.processing_options&.fetch("model", nil)
        }.compact
      )
    end
    private_class_method :record_stopped

    def self.transition(job, action, token)
      connection = ApplicationRecord.connection
      connection.exec_query("SELECT transition_ai_browser_audio_run(#{job.id}, #{connection.quote(action)}, #{connection.quote(token)})").rows.dig(0, 0) == true
    end
  end
end
