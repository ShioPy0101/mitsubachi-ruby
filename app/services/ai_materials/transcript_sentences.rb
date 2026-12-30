module AiMaterials
  # 録音の語から文を作り直す。区切りは語の間ごとに、根拠の強いものから決める。
  #   1. 文字起こしの無い音声を挟む（gap）: 区切る。間の文は分からない。異常反復を除いた所も同じ。
  #   2. 同じ補正のまとまりの中: つなぐ（補正後の文を切らない）。
  #   3. 全体補正が文に分けた答え（review_start。ReviewSentences が語と照合したもの）: 文の始まりなら区切り、文の途中なら
  #      句読点があってもつなぐ。素材の最初の語の答えは、直前の素材の文の続きかどうかを表す。
  #   4. 答えが無いか、照合できなかった語の前: 文末の句読点（小数点は除く）で区切る。
  #   5. それ以外: つなぐ。根拠の弱い区切りは作らない。素材やバッチの境目・間の長さは文の終わりの根拠にしない。
  # MAX_CHARS を超える文だけは、確かな時刻の間で最も長いところで区切る（limit）。確かな間が無ければ切らない。
  # 文の範囲は、時刻の確かな語はその時刻、確かでない語はありうる範囲を含めるので、推定を含む語の音声も落とさない。
  module TranscriptSentences
    MAX_CHARS = 400
    Unit = Struct.new(:words, :text, keyword_init: true)

    module_function

    def rebuild!(job)
      words = job.ai_audio_transcript_words.order(:origin_ms, :position)
        .select(:id, :origin_ms, :position, :text, :timing, :start_ms, :end_ms, :bound_start_ms, :bound_end_ms,
          :group_leader_id, :corrected_text, :review_start).to_a
      pending = pending_origins(job)
      gaps = TranscriptRecovery.gap_positions(job)
      sentences = []
      current = nil
      basis = "first"
      units(words).each do |unit|
        if current
          previous = current.last
          boundary = boundary(previous, unit, pending, gaps)
          if boundary
            sentences << [ current, basis ]
            current = nil
            basis = boundary
          end
        end
        (current ||= []) << unit
      end
      sentences << [ current, basis ] if current
      sentences = sentences.flat_map { |members, start_basis| limit(members, start_basis) }
      save!(job, sentences)
    end

    # 語はあるのに文章区間がまだ無い録音。語の表への移行より前の録音は、プレビューを初めて開いたときに
    # 文章区間を作るので、一度も開かれていないと検索に出ない。
    def missing_jobs
      AiAudioJob.where(state: "completed")
        .where("EXISTS (SELECT 1 FROM ai_audio_transcript_words AS word WHERE word.ai_audio_job_id = ai_audio_jobs.id)")
        .where("NOT EXISTS (SELECT 1 FROM ai_audio_transcript_sentences AS sentence WHERE sentence.ai_audio_job_id = ai_audio_jobs.id)")
    end

    # missing_jobs の文章区間を作る。途中で止めても、残りからやり直せる。
    #
    # @return [Integer] 作った（dry_run なら作る予定の）録音の数
    def backfill!(dry_run:)
      return missing_jobs.count if dry_run

      created = 0
      missing_jobs.find_each do |job|
        rebuild!(job)
        created += 1
      rescue ActiveRecord::RecordNotUnique
        # 同時にプレビューを開いた利用者の側で作られた。
        next
      end
      created
    end

    # 補正のまとまりを1単位にする。まとまりが（表示の割り当ての都合で）途中で分かれたときは、
    # 補正後の文を最初の部分にだけ置く。
    def units(words)
      corrected = words.select { |word| word.group_leader_id == word.id && word.corrected_text.present? }.to_h { |word| [ word.id, word.corrected_text ] }
      placed = Set.new
      words.chunk_while { |a, b| a.group_leader_id && a.group_leader_id == b.group_leader_id }.map do |members|
        group = members.first.group_leader_id
        text = if group && corrected.key?(group)
          placed.add?(group) ? corrected.fetch(group) : ""
        else
          TranscriptWords.join(members.map(&:text))
        end
        Unit.new(words: members, text: text)
      end
    end

    def boundary(previous, unit, pending, gaps = [])
      left, right = previous.words.last, unit.words.first
      return "gap" if pending.any? { |origin| origin > left.origin_ms && origin <= right.origin_ms }
      return "gap" if gaps.any? { |gap| (gap <=> [ left.origin_ms, left.position ]).positive? && (gap <=> [ right.origin_ms, right.position ]) <= 0 }
      return ("review" if right.review_start) unless right.review_start.nil?

      "punctuation" if sentence_end?(previous.text, unit.text)
    end

    def sentence_end?(text, following)
      return false unless text.match?(/[。！？!?．.][」』）”’"']*\s*\z/)
      # Decimal points, unlike sentence punctuation, join the surrounding digits.
      return false if text.match?(/[0-9][.．]\z/) && following.match?(/\A[0-9]/)

      true
    end

    # 文字起こしがまだ無い（または失敗した）音声の始まり。語の順序（origin_ms）の上で、そこを挟む語はつながない。
    def pending_origins(job)
      if job.batch_transcription?
        job.ai_audio_transcription_batches.where.not(state: "completed").pluck(:parts).map { |parts| parts.first.fetch("source_start_ms") }
      else
        job.ai_audio_segments.left_joins(:ai_audio_analysis)
          .where("ai_audio_analyses.id IS NULL OR ai_audio_analyses.transcription_state <> 'succeeded'").pluck(:start_ms)
      end
    end

    def limit(members, start_basis)
      return [ [ members, start_basis ] ] if members.sum { |unit| unit.text.length } <= MAX_CHARS || members.size < 2

      pauses = members.each_cons(2).each_with_index.filter_map do |(left, right), index|
        before, after = left.words.last, right.words.first
        next unless before.timing == "timed" && after.timing == "timed"

        [ after.start_ms - (before.end_ms || before.start_ms), index + 1 ]
      end
      return [ [ members, start_basis ] ] if pauses.empty?

      cut = pauses.max_by(&:first).last
      limit(members.first(cut), start_basis) + limit(members.drop(cut), "limit")
    end

    def save!(job, sentences)
      now_rows = sentences.each_with_index.map do |(members, start_basis), index|
        words = members.flat_map(&:words)
        { ai_audio_job_id: job.id, position: index + 1, text: TranscriptWords.join(members.map(&:text)),
          start_ms: words.map { |word| [ word.start_ms, word.bound_start_ms ].compact.min }.min,
          end_ms: words.map { |word| [ word.end_ms, word.start_ms, word.bound_end_ms ].compact.max }.max,
          precise: words.all? { |word| word.timing == "timed" }, start_basis: start_basis, word_count: words.size }
      end
      AiAudioTranscriptSentence.transaction do
        AiAudioTranscriptSentence.where(ai_audio_job_id: job.id).delete_all
        AiAudioTranscriptSentence.insert_all!(now_rows) if now_rows.any?
        ids = sentences.each_with_index.flat_map { |(members, _), index| members.flat_map(&:words).map { |word| [ word.id, index + 1 ] } }
        AiAudioTranscriptWord.where(ai_audio_job_id: job.id).update_all(sentence_position: nil)
        ids.each_slice(10_000) do |slice|
          binds = [ ActiveRecord::Relation::QueryAttribute.new("ids", "{#{slice.map(&:first).join(",")}}", ActiveModel::Type::String.new),
            ActiveRecord::Relation::QueryAttribute.new("positions", "{#{slice.map(&:last).join(",")}}", ActiveModel::Type::String.new) ]
          AiAudioTranscriptWord.connection.exec_update(<<~SQL, "AI transcript sentence positions", binds)
            UPDATE ai_audio_transcript_words AS word SET sentence_position = given.position
            FROM unnest($1::bigint[], $2::integer[]) AS given(id, position) WHERE word.id = given.id
          SQL
        end
      end
    end
  end
end
