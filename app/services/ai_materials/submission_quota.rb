module AiMaterials
  # 一括処理を始められる回数。テナント単位で、受け付けた submission を UTC の日ごとに数える
  # （ほかの利用量の集計と同じ日付境界）。数えるのは開始の1回だけで、素材の数・再送・工程の再試行は影響しない。
  #
  # システム側の問題で全件が失敗した submission は数えない。返還は列に記録せず、ジョブの状態から毎回求める。
  # 失敗は Go も書くので、二重に管理すると食い違うため。失敗を再試行すると、また1回として数える（readmit!）。
  # 上限はポリシーの利用量制限が有効なときだけ効く。NULL は上限なし、0 は実行不可。
  class SubmissionQuota
    # 組織ごとの advisory lock の1つ目の鍵。文字起こしなどの受付（UsageBudget）を待たせないよう、鍵を分ける。
    LOCK_NAMESPACE = 1_734_026_882
    MESSAGE = "本日の一括処理の実行回数が上限に達しました"
    # システム起因ではない失敗。元音声の取り下げ・利用枠や保存容量の上限と、利用者の端末だけが申告する失敗。
    TENANT_FAILURES = [ *BatchTranscription::TENANT_FAILURES, DriveItems::StorageQuota::CODE.to_s, "browser_vad_failed" ].freeze

    class Exceeded < StandardError
      attr_reader :details

      def initialize(details)
        super("batch_submission_limit")
        @details = details
      end
    end

    # 失敗した処理を再試行する前に、状態を変えるトランザクションの中で呼ぶ。返還した回数を別の一括処理が使った後に
    # 再試行すると上限を超えるので、もう一度受け付けられるかを確かめる。返還していなければ何もしない。
    # @raise [Exceeded] 返還した回数が、すでに使われている
    def self.readmit!(job)
      submission = job.ai_audio_submission
      new(job.organization).readmit!(submission) if submission&.batch?
    end

    def initialize(organization, now: Time.current)
      @organization = organization
      @now = now.utc
    end

    def usage
      used = count
      { limit: limit, used: used, remaining: limit && [ limit - used, 0 ].max, resets_at: UsageBudget::PERIOD_ENDS.fetch(:daily).call(@now).iso8601 }
    end

    # 開始の行を作るトランザクションの中で呼ぶ。メンバーの行のロックだけでは別のメンバーの同時実行を
    # 直列にできないので、組織の鍵で数えてから作るまでを1つずつにする。ロックは呼び出し側の終わりまで保つ。
    def admit!
      return unless limit

      lock!
      raise Exceeded, usage if count >= limit
    end

    def readmit!(submission)
      return unless limit

      lock!
      raise Exceeded, usage if refunded(started_today).exists?(submission.id) && count >= limit
    end

    def count
      started_today.where.not(id: refunded(started_today).select(:id)).count
    end

    private

    def started_today
      AiAudioSubmission.batch.where(organization: @organization, started_at: @now.beginning_of_day..)
    end

    # 返還する submission。すべてのジョブがシステム起因で失敗し、文字起こしを1件も得ておらず、動いている処理も無いもの。
    # ジョブは素材の1つが失敗した時点で failed になり得るので、残りの素材とバッチも確かめる。早く返すと、残りが
    # 成功したときに上限を超える。
    def refunded(submissions)
      jobs = AiAudioJob.where("ai_audio_jobs.ai_audio_submission_id = ai_audio_submissions.id")
      not_failed = jobs.where(Arel.sql(SubmissionProgress.outcome_sql).not_eq("failed"))
      charged = not_failed.or(jobs.where(<<~SQL.squish, tenant: TENANT_FAILURES, unfinished: BatchTranscription::UNFINISHED_STATES))
        ai_audio_jobs.error_code IN (:tenant)
          OR EXISTS (
            SELECT 1 FROM ai_audio_segments AS segment JOIN ai_audio_analyses AS analysis ON analysis.ai_audio_segment_id = segment.id
            WHERE segment.ai_audio_job_id = ai_audio_jobs.id AND (
              analysis.error_code IN (:tenant)
              OR (analysis.transcription_state = 'succeeded' AND COALESCE(analysis.transcription, '') <> '')
              OR analysis.transcription_state IN ('queued', 'running') OR analysis.summary_state IN ('queued', 'running')))
          OR EXISTS (
            SELECT 1 FROM ai_audio_transcription_batches AS batch
            WHERE batch.ai_audio_job_id = ai_audio_jobs.id AND batch.state IN (:unfinished))
      SQL
      submissions.where(refund_on_failure: true).where(jobs.arel.exists).where(charged.arel.exists.not)
    end

    # 数えてから行を作る（または再開する）までを、組織ごとに1つずつにする。ロックは呼び出し側のトランザクションの終わりまで保つ。
    def lock!
      AiAudioSubmission.connection.execute(
        AiAudioSubmission.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?, ?)", LOCK_NAMESPACE, @organization.id % (2**31) ])
      )
    end

    def limit
      UsageBudget.enforced_limits(@organization)&.fetch(AiUsagePolicy::SUBMISSION_LIMIT_ATTRIBUTE)
    end
  end
end
