module AiMaterials
  # 開始した処理が、すべての工程を終えたかを決める。
  #
  # SubmissionProgress は画面の表示用で、まだ作られていない工程を「無い」と読む。ここでは逆に、行う予定の工程が
  # すべて終わりの状態になったことを確かめる。工程の予定は開始時に決まる（processing_options と、同じ transaction で
  # 作る全体補正の行）。工程の切り替わりも1つの transaction なので、1つの問い合わせで見れば途中の状態は現れず、
  # 時間をおいて見直す必要がない。
  #
  # 完了を書く側（Rails の複数の経路と、DB に直接書く Go）ごとに印を付けないのは、書き漏らしと食い違いを防ぐため。
  module SubmissionCompletion
    module_function

    # @param submissions [ActiveRecord::Relation<AiAudioSubmission>]
    # @return [ActiveRecord::Relation<AiAudioSubmission>] 音声のジョブがあり、そのすべてが終わったもの
    def settled(submissions)
      jobs = AiAudioJob.where("ai_audio_jobs.ai_audio_submission_id = ai_audio_submissions.id")
      unsettled = jobs.where.not(Arel.sql(job_settled_sql))
      submissions.where(jobs.arel.exists).where.not(unsettled.arel.exists)
    end

    # どの列も NULL のまま比較すると「分からない」になり、終わっていないものを見落とす。必ず真偽に直してから使う。
    def job_settled_sql
      <<~SQL.squish
        ai_audio_jobs.state = 'failed' OR (
          ai_audio_jobs.state = 'completed'
          AND NOT EXISTS (SELECT 1 FROM ai_audio_transcription_batches AS batch
            WHERE batch.ai_audio_job_id = ai_audio_jobs.id AND batch.state NOT IN ('completed', 'failed'))
          AND NOT EXISTS (SELECT 1 FROM ai_audio_segments AS segment
            LEFT JOIN ai_audio_analyses AS analysis ON analysis.ai_audio_segment_id = segment.id
            WHERE segment.ai_audio_job_id = ai_audio_jobs.id AND (
              (COALESCE(ai_audio_jobs.processing_options->>'transcription', 'none') <> 'none'
                AND COALESCE(analysis.transcription_state, 'idle') NOT IN ('succeeded', 'failed'))
              OR COALESCE(analysis.summary_state, 'idle') IN ('queued', 'running')))
          AND NOT (#{review_pending_sql})
        )
      SQL
    end

    # 全体補正は、始める前の待機も終わっていないものとして扱う。前の工程が失敗すると、二段階の処理では Go が待機を
    # 失敗に変える。それ以外の処理では待機のまま残り、もう始まらないので、終わったものとして扱う。
    def review_pending_sql
      return "FALSE" unless CollectionReview.available?

      <<~SQL.squish
        EXISTS (SELECT 1 FROM #{CollectionReview::TABLE} AS review
          WHERE review.audio_job_id = ai_audio_jobs.id AND review.state NOT IN ('succeeded', 'failed', 'skipped')
            AND NOT (review.state = 'waiting'
              AND COALESCE(ai_audio_jobs.processing_options->>'collection_pipeline', '') <> 'two_stage'
              AND EXISTS (SELECT 1 FROM ai_audio_segments AS segment
                JOIN ai_audio_analyses AS analysis ON analysis.ai_audio_segment_id = segment.id
                WHERE segment.ai_audio_job_id = ai_audio_jobs.id
                  AND 'failed' IN (analysis.transcription_state, analysis.summary_state))))
      SQL
    end
  end
end
