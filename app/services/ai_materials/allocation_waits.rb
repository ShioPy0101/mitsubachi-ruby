module AiMaterials
  # テナントの利用枠（組織の上限）で待っている処理を、すぐ再評価させる。提供元の利用枠による待機には触れない。
  # 再評価では処理の直前に今のポリシーで判定し直すので、まだ上限を超えていれば同じ回復時刻まで待ち直す。
  module AllocationWaits
    REVIEW_FUNCTION = "wake_ai_audio_collection_allocation_waits(bigint[])"

    # 上限を緩めたか（どれかの期間で前より多く使えるか）。enforced_limits の形で、nil は制限なし。
    # 一括処理の実行回数は受付だけを決め、待っている処理が無いので見ない。
    def self.relaxed?(before, after)
      return false if before.nil?
      return true if after.nil?

      AiUsagePolicy::ALLOCATION_LIMIT_ATTRIBUTES.any? { |name| before[name] && (after[name].nil? || after[name] > before[name]) }
    end

    # 呼び出し側のトランザクションで、待機中の処理の次回の時刻を今にする。数を返す。
    def self.wake!(organization_ids)
      return { analyses: 0, batches: 0, reviews: 0 } if organization_ids.empty?

      now = Time.current
      jobs = AiAudioJob.where(organization_id: organization_ids)
      analyses = AiAudioAnalysis.where(ai_audio_segment_id: AiAudioSegment.where(ai_audio_job_id: jobs.select(:id)).select(:id))
        .where(error_code: "quota_waiting", allocation_wait: true).where("available_at > ?", now)
        .update_all(available_at: now, updated_at: now)
      batches = AiAudioTranscriptionBatch.where(ai_audio_job_id: jobs.select(:id), state: "quota_waiting", allocation_wait: true)
        .where("available_at > ?", now).update_all(available_at: now, updated_at: now)
      { analyses: analyses, batches: batches, reviews: wake_reviews(organization_ids) }
    end

    # 全体補正の待機は Go の表にある。Go の関数があるときだけ呼ぶ（Go の migration より先に Rails が出ても動く）。
    def self.wake_reviews(organization_ids)
      return 0 unless CollectionReview.available?

      connection = ActiveRecord::Base.connection
      return 0 unless connection.select_value("SELECT to_regprocedure('#{REVIEW_FUNCTION}') IS NOT NULL")

      sql = ActiveRecord::Base.sanitize_sql_array([ "SELECT wake_ai_audio_collection_allocation_waits(ARRAY[?]::bigint[])", organization_ids.map(&:to_i) ])
      connection.select_value(sql, "Wake AI collection allocation waits").to_i
    end
  end
end
