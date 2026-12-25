module AiMaterials
  # 文章区間の「いま利用者に見せる本文」を決める唯一の場所。人が直した本文があればその最新リビジョン、
  # 無ければ文章区間の本文（補正後の AI の出力）。プレビュー（TranscriptQuery）と検索（TranscriptSearch）が
  # 別々に判断すると、検索に出た文がプレビューに無いという食い違いが起きるため、両方がここを使う。
  #
  # 編集は文章区間の ID ではなく最初と最後の語に結びついている（文章区間は補正のたびに作り直される）。
  # 語の範囲が今の文章区間と完全に一致する編集だけを当てる。前後にずれた古い編集を当てると、
  # 別の範囲の本文を表示してしまう。
  module CurrentSentences
    # 編集のある文章区間ごとに 1 行。過去のリビジョンと、語の text（補正前の生出力）は選ばない。
    # 呼び出し側は末尾に AND 条件を足して録音を絞れる。
    EDITED_SQL = <<~SQL.freeze
      SELECT sentence.id AS sentence_id, sentence.ai_audio_job_id, revision.text, edit.head_number AS revision
      FROM ai_audio_transcript_edits AS edit
      JOIN ai_audio_transcript_revisions AS revision
        ON revision.ai_audio_transcript_edit_id = edit.id AND revision.number = edit.head_number
      JOIN ai_audio_transcript_words AS first_word
        ON first_word.id = edit.first_word_id AND first_word.ai_audio_job_id = edit.ai_audio_job_id
      JOIN ai_audio_transcript_words AS last_word
        ON last_word.id = edit.last_word_id AND last_word.ai_audio_job_id = edit.ai_audio_job_id
        AND last_word.sentence_position = first_word.sentence_position
      JOIN ai_audio_transcript_sentences AS sentence
        ON sentence.ai_audio_job_id = edit.ai_audio_job_id AND sentence.position = first_word.sentence_position
      WHERE NOT EXISTS (
        SELECT 1 FROM ai_audio_transcript_words AS word
        WHERE word.ai_audio_job_id = edit.ai_audio_job_id AND word.sentence_position = sentence.position
          AND ((word.origin_ms, word.position) < (first_word.origin_ms, first_word.position)
            OR (word.origin_ms, word.position) > (last_word.origin_ms, last_word.position))
      )
    SQL

    module_function

    # @return [ActiveRecord::Relation<AiAudioTranscriptSentence>] current_text と current_revision を持つ行（録音の順）
    def for(job)
      AiAudioTranscriptSentence.where(ai_audio_job_id: job.id).order(:position)
        .joins("LEFT JOIN (#{EDITED_SQL}) AS edited ON edited.sentence_id = ai_audio_transcript_sentences.id " \
          "AND edited.ai_audio_job_id = ai_audio_transcript_sentences.ai_audio_job_id")
        .select("ai_audio_transcript_sentences.*", "COALESCE(edited.text, ai_audio_transcript_sentences.text) AS current_text",
          "COALESCE(edited.revision, 0) AS current_revision")
    end
  end
end
