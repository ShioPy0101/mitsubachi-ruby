module AiMaterials
  # 人による文章区間の本文の修正と、その履歴（TranscriptQuery の文章区間に重ねて表示する）。
  # AI の出力（語・補正・作り直される文章区間）は書き換えない。編集は文章区間の語の範囲に結びつけ、
  # 最初の編集のときの AI の本文と元の時刻を残す。リビジョンは追記だけで、復元も新しいリビジョンになる。
  # 同じ範囲を同時に直したときは、基にしたリビジョンが最新でなければ受け付けない（Conflict）。
  module TranscriptRevisions
    class Invalid < StandardError; end

    class Conflict < StandardError
      attr_reader :state

      def initialize(state)
        @state = state
        super("transcript revision conflict")
      end
    end

    MAX_TEXT = 10_000

    module_function

    # 文章区間（現在の ID）の最初と最後の語。語の順序（origin_ms, position）で決める。
    def word_range(job, sentence)
      words = job.ai_audio_transcript_words.where(sentence_position: sentence.position).order(:origin_ms, :position)
      first, last = words.first, words.last
      raise Invalid unless first && last

      [ first.id, last.id ]
    end

    # 文章区間の ID ごとの編集（範囲が今の文章区間と一致するものだけ）。
    def for_sentences(job)
      edits = job.ai_audio_transcript_edits.to_a
      return {} if edits.empty?

      ranges = job.ai_audio_transcript_words.where.not(sentence_position: nil).order(:origin_ms, :position)
        .pluck(:sentence_position, :id).group_by(&:first).transform_values { |rows| [ rows.first.last, rows.last.last ] }
      by_range = edits.index_by { |edit| [ edit.first_word_id, edit.last_word_id ] }
      job.ai_audio_transcript_sentences.pluck(:id, :position).each_with_object({}) do |(id, position), found|
        edit = ranges[position] && by_range[ranges[position]]
        found[id] = edit if edit
      end
    end

    def state(sentence, edit)
      revisions = edit ? edit.revisions.includes(:user).to_a : []
      {
        sentence_id: sentence.id, head: edit&.head_number || 0,
        original: { text: edit&.original_text || sentence.text, start_ms: edit&.original_start_ms || sentence.start_ms,
          end_ms: edit&.original_end_ms || sentence.end_ms },
        revisions: revisions.map do |revision|
          { number: revision.number, parent: revision.parent_number, text: revision.text, restored_from: revision.restored_from_number,
            user: revision.user && { id: revision.user.id, name: revision.user.safe_display_name }, created_at: revision.created_at }
        end
      }
    end

    # 補正前の文字起こし。文章区間の語の text（補正で書き換えない）だけをつなぎ、corrected_text は使わない。
    # 編集・復元の基にはならないので state には含めない。閲覧できる利用者の判断は呼び出し側で行う。
    #
    # @return [String, nil] 語が残っていない、または空のときは nil
    def raw_text(job, sentence)
      texts = job.ai_audio_transcript_words.where(sentence_position: sentence.position).order(:origin_ms, :position).pluck(:text)
      TranscriptWords.join(texts).presence
    end

    # 文章生成モデルの補正結果（駅名の意思決定より前）のうち、この文章区間に当たる部分。結果は素材の区間ごとに
    # 残っているので、元の文字起こしと対応づけて切り出す。raw_text と同じく閲覧だけに使い、判断は呼び出し側で行う。
    #
    # 意思決定モデルを使わなかった録音では、これがそのまま AI の初期出力なので、同じ本文を二重に見せない。
    #
    # @return [String, nil] 残っていない区間（この列ができる前の解析など）を含むとき、または空のときは nil
    def text_model_text(job, sentence)
      return unless CollectionReview.proper_nouns_decided?(job.id)

      found = 0
      texts = job.ai_audio_segments.where(start_ms: ..sentence.end_ms, end_ms: sentence.start_ms..).order(:position)
        .includes(:ai_audio_analysis).filter_map do |segment|
        words = TranscriptWords.display_words(segment).to_a
        indexes = words.each_index.select { |index| words[index].sentence_position == sentence.position }
        next if indexes.empty?

        analysis = segment.ai_audio_analysis
        base, revised = analysis&.transcription, analysis&.text_model_transcription
        offsets = TranscriptCorrections.text_offsets(base, words) if base.present? && revised.present?
        return unless offsets

        found += indexes.size
        TextAlignment.new(base, revised).slice(offsets[indexes.first].first, offsets[indexes.last].last)
      end
      # 一部の語しか見つからない文章区間は、欠けた本文を結果として見せない。
      return unless found == sentence.word_count

      TranscriptWords.join(texts).presence
    end

    def show(job, sentence)
      state(sentence, find(job, sentence))
    end

    def find(job, sentence)
      first, last = word_range(job, sentence)
      job.ai_audio_transcript_edits.find_by(first_word_id: first, last_word_id: last)
    end

    # text を新しいリビジョンにする。restore に過去のリビジョン番号（0 は AI の本文）を渡すと、その本文に戻す。
    def revise!(job:, sentence:, user:, base:, text: nil, restore: nil)
      raise Invalid unless base.is_a?(Integer) && base >= 0
      raise Invalid unless restore.nil? || (restore.is_a?(Integer) && restore >= 0)

      first, last = word_range(job, sentence)
      AiAudioTranscriptEdit.transaction do
        edit = job.ai_audio_transcript_edits.lock.find_or_initialize_by(first_word_id: first, last_word_id: last)
        if edit.new_record?
          edit.assign_attributes(original_text: sentence.text, original_start_ms: sentence.start_ms, original_end_ms: sentence.end_ms,
            original_word_count: sentence.word_count)
        end
        raise Conflict, state(sentence, edit.new_record? ? nil : edit) unless edit.head_number == base

        if restore
          raise Invalid unless restore < edit.head_number || (restore.zero? && edit.head_number.positive?)
          text = edit.text_at(restore)
        end
        raise Invalid unless text.is_a?(String) && text.strip.present? && text.length <= MAX_TEXT && !text.match?(/[\u0000-\u0008\u000B\u000C\u000E-\u001F]/)
        current = edit.head_number.zero? ? edit.original_text : edit.text_at(edit.head_number)
        return state(sentence, edit.new_record? ? nil : edit) if text == current

        number = edit.head_number + 1
        edit.head_number = number
        edit.save!
        edit.revisions.create!(number: number, parent_number: number - 1, text: text, user: user, restored_from_number: restore)
        state(sentence, edit.reload)
      end
    rescue ActiveRecord::RecordNotFound
      raise Invalid
    rescue ActiveRecord::RecordNotUnique
      # 同じ範囲の最初の編集が同時に保存された。
      raise Conflict, show(job, sentence)
    end
  end
end
