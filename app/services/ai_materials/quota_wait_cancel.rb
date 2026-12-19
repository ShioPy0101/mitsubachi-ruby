module AiMaterials
  # 利用枠の回復待ちを取り消す（アップロードした本人、またはシステム管理者が行う）。
  # 待っている工程だけを止め、完了した工程と作成済みの素材は残す。取り消しは
  # 失敗ではない（error_code quota_wait_cancelled / review_cancelled）。まだ送って
  # いない確保は返す。後から既存の再試行で再開できる。提供元の障害による
  # 再試行待ちは取り消さない。
  class QuotaWaitCancel
    CODE = "quota_wait_cancelled"

    def self.call(job, actor:, via:)
      new(job, actor: actor, via: via).call
    end

    def initialize(job, actor:, via:)
      @job = job
      @actor = actor
      @via = via
    end

    # 取り消した工程（transcription / naming / review）を返す。無ければ空。
    def call
      stages = @job.with_lock do
        cancelled = []
        cancelled << "transcription" if cancel_batches
        { "transcription" => :transcription_state, "naming" => :summary_state }.each do |stage, column|
          cancelled << stage if cancel_analyses(column, stage == "transcription" ? "transcription" : "summary") && !cancelled.include?(stage)
        end
        cancelled << "review" if CollectionReview.cancel_quota_wait(@job.id)
        cancelled
      end
      audit(stages) if stages.any?
      stages
    end

    private

    # 文字起こしバッチは、待っている区間ごと「再試行できる失敗」にする（既存の再試行で再開）。
    def cancel_batches
      batches = @job.ai_audio_transcription_batches.where(state: "quota_waiting").lock.to_a
      batches.each do |batch|
        batch.update!(state: "failed", retryable: true, lease_token: nil, lease_expires_at: nil)
        segment_ids = Array(batch.parts).filter_map { |part| part["segment_id"] if part.is_a?(Hash) }
        AiAudioAnalysis.where(ai_audio_segment_id: segment_ids).where.not(transcription_state: "succeeded").find_each do |analysis|
          analysis.update!(transcription_state: "failed", error_code: CODE)
          release_reservations(analysis, "transcription")
        end
      end
      batches.any?
    end

    def cancel_analyses(column, operation)
      analyses = AiAudioAnalysis.where(ai_audio_segment_id: @job.ai_audio_segments.select(:id),
        error_code: "quota_waiting", column => "queued").lock.to_a
      analyses.each do |analysis|
        analysis.update!(column => "failed", error_code: CODE, available_at: nil)
        release_reservations(analysis, operation)
      end
      analyses.any?
    end

    # 待っている間はまだ送っていないので、確保を返す（利用配分に数えない）。
    def release_reservations(analysis, operation)
      analysis.ai_audio_analysis_usages.where(operation: operation, state: "reserved").update_all(state: "released", updated_at: Time.current)
    end

    def audit(stages)
      details = { stages: stages, cancelled_by: @via }
      AiAuditEvent.create!(organization_id: @job.organization_id, actor_user_id: @actor.id, audio_job_id: @job.id,
        event: "quota_wait_cancelled", operation: "quota_wait", details: details)
      Rails.logger.info({ event: "ai_quota_wait.cancelled", organization_id: @job.organization_id, audio_job_id: @job.id,
        actor_user_id: @actor.id, **details }.to_json)
    end
  end
end
