module AiMaterials
  # 一括処理全体の進み具合。ジョブ・文字起こし・全体補正の状態から、まとめて1回の問い合わせで求める。
  # 履歴の一覧でジョブごとに状態を読むと問い合わせが素材の数だけ増えるため、一覧と詳細の両方でこれを使う。
  #
  # 素材ごとの結果: preparing（発話検出・分割）、processing（文字起こし・補正）、interrupted（人が止めた）、
  # failed、completed。全体は、動いている素材があればその状態、なければ残りの組み合わせで決まる。
  module SubmissionProgress
    module_function

    # @return [Hash{Integer => Hash}] submission の id ごとの state・source_count・completed_count・failed_count
    def for(submissions)
      ids = submissions.map(&:id)
      return {} if ids.empty?

      rows = AiAudioJob.where(ai_audio_submission_id: ids).group(:ai_audio_submission_id)
        .group(Arel.sql(outcome_sql)).count
      counts = Hash.new { |hash, id| hash[id] = Hash.new(0) }
      rows.each { |(id, outcome), count| counts[id][outcome] += count }
      ids.index_with do |id|
        count = counts[id]
        { state: state(count), source_count: count.values.sum, completed_count: count["completed"], failed_count: count["failed"] }
      end
    end

    def state(count)
      return "preparing" if count["preparing"].positive?
      return "processing" if count["processing"].positive?
      return "interrupted" if count["interrupted"].positive?
      return "completed" if count["failed"].zero?

      count["completed"].zero? ? "failed" : "completed_with_errors"
    end

    # Go の表（ブラウザ処理・全体補正）は、Go の migration がまだの環境では参照しない。
    def outcome_sql
      run = BrowserRun.available? ? <<~SQL : "FALSE"
        EXISTS (SELECT 1 FROM #{BrowserRun::TABLE} AS run WHERE run.audio_job_id = ai_audio_jobs.id
          AND (run.state IN ('interrupted', 'ended') OR (run.state = 'active' AND run.expires_at <= now())))
      SQL
      review = ->(condition) {
        next "FALSE" unless CollectionReview.available?

        "EXISTS (SELECT 1 FROM #{CollectionReview::TABLE} AS review WHERE review.audio_job_id = ai_audio_jobs.id AND #{condition})"
      }
      analysis = ->(condition) {
        "EXISTS (SELECT 1 FROM ai_audio_segments AS segment LEFT JOIN ai_audio_analyses AS analysis ON analysis.ai_audio_segment_id = segment.id " \
          "WHERE segment.ai_audio_job_id = ai_audio_jobs.id AND #{condition})"
      }
      browser_pending = "ai_audio_jobs.processing_options->>'transcription' = 'browser' AND " +
        analysis.call("analysis.transcription_state IS DISTINCT FROM 'succeeded'")
      <<~SQL.squish
        CASE
          WHEN ai_audio_jobs.state = 'failed' THEN 'failed'
          WHEN #{run} AND (ai_audio_jobs.state <> 'completed' OR (#{browser_pending})) THEN 'interrupted'
          WHEN ai_audio_jobs.state <> 'completed' AND ai_audio_jobs.material_phase IN ('transcribing', 'finalizing') THEN 'processing'
          WHEN ai_audio_jobs.state <> 'completed' THEN 'preparing'
          WHEN #{analysis.call("analysis.error_code = '#{QuotaWaitCancel::CODE}'")} OR #{review.call("review.error_code = 'review_cancelled'")} THEN 'interrupted'
          WHEN #{review.call("review.state = 'failed'")} THEN 'failed'
          WHEN #{analysis.call("(analysis.transcription_state IN ('queued', 'running') OR analysis.summary_state IN ('queued', 'running'))")}
            OR #{review.call("review.state IN ('running', 'applying')")} THEN 'processing'
          WHEN #{analysis.call("(analysis.transcription_state = 'failed' OR analysis.summary_state = 'failed')")} THEN 'failed'
          WHEN #{review.call("review.state = 'waiting'")} OR (#{browser_pending}) THEN 'processing'
          ELSE 'completed'
        END
      SQL
    end
  end
end
