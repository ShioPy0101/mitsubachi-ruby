module AiMaterials
  # 一括処理を始められる回数。テナント単位で、受け付けた submission を UTC の日ごとに数える
  # （ほかの利用量の集計と同じ日付境界）。数えるのは開始の1回だけで、素材の数・再送・工程の再試行は影響しない。
  # 上限はポリシーの利用量制限が有効なときだけ効く。NULL は上限なし、0 は実行不可。
  class SubmissionQuota
    # 組織ごとの advisory lock の1つ目の鍵。文字起こしなどの受付（UsageBudget）を待たせないよう、鍵を分ける。
    LOCK_NAMESPACE = 1_734_026_882

    class Exceeded < StandardError
      attr_reader :details

      def initialize(details)
        super("batch_submission_limit")
        @details = details
      end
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

      connection = AiAudioSubmission.connection
      connection.execute(AiAudioSubmission.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?, ?)", LOCK_NAMESPACE, @organization.id % (2**31) ]))
      raise Exceeded, usage if count >= limit
    end

    def count
      AiAudioSubmission.batch.where(organization: @organization, started_at: @now.beginning_of_day..).count
    end

    private

    def limit
      UsageBudget.enforced_limits(@organization)&.fetch(AiUsagePolicy::SUBMISSION_LIMIT_ATTRIBUTE)
    end
  end
end
