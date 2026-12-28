module AiMaterials
  module Tracing
    # 文字起こしの段階ごとの比較。素材ごとに、割り当てた文・文章補正後・最終の補正後・利用者に見えている文を並べる。
    # 提供元が返した文と Gateway が取り出した語は、要求の側（RequestContent）にある。
    class JobTranscripts
      PER_PAGE = 20
      UNASSIGNED_LIMIT = 500

      def initialize(job)
        @job = job
      end

      def page(number)
        segments = @job.ai_audio_segments.order(:position)
        total = segments.count
        rows = segments.offset((number - 1) * PER_PAGE).limit(PER_PAGE).includes(:ai_audio_analysis).to_a
        delivered = delivered_sentences(rows)
        changes = changes_by_segment(rows)
        @missing = TranscriptRecovery.missing_ranges(@job)
        { data: rows.map { |segment| segment_json(segment, delivered[segment.id] || [], changes[segment.id] || []) },
          material_boundaries: number == 1 ? @job.boundary_review&.fetch("boundaries", nil) : nil,
          unassigned: unassigned, meta: { current_page: number, per_page: PER_PAGE, total_count: total, total_pages: [ (total.to_f / PER_PAGE).ceil, 1 ].max } }
      end

      private

      def segment_json(segment, delivered, changes)
        analysis = segment.ai_audio_analysis
        assigned = analysis&.transcription if analysis&.transcription_state == "succeeded"
        # 無い段階は nil のままにする。前の段階の文を写して、補正が行われたように見せない。
        { id: segment.id, position: segment.position, start_ms: segment.start_ms, end_ms: segment.end_ms,
          # 文が空でも、欠けている素材は発話が無かったのではない。
          transcript_missing: TranscriptRecovery.missing?(segment, @missing),
          assigned: assigned, text_model: analysis&.text_model_transcription,
          corrected: analysis&.summary&.fetch("corrected_transcription", nil),
          correction_status: analysis&.summary&.fetch("correction_status", nil),
          changes: changes, delivered: delivered }
      end

      # 利用者の画面と同じ本文（人の編集があればそれ）。文は素材をまたぐことがあるので、始まる素材に1回だけ出す。
      def delivered_sentences(rows)
        return {} if rows.empty?

        sentences = CurrentSentences.for(@job)
          .where(ai_audio_transcript_sentences: { start_ms: rows.first.start_ms..rows.last.end_ms }).to_a
        last = @job.ai_audio_segments.maximum(:end_ms)
        sentences.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |sentence, result|
          segment = rows.find { |row| sentence.start_ms >= row.start_ms && (sentence.start_ms < row.end_ms || (sentence.start_ms == last && row.end_ms == last)) }
          next unless segment

          result[segment.id] << { id: sentence.id, start_ms: sentence.start_ms, end_ms: sentence.end_ms, text: sentence["current_text"],
            edited: sentence["current_revision"].to_i.positive? }
        end
      end

      # 補正で変わった語のまとまり。語には補正前の文と時刻がそのまま残っている（TranscriptCorrections）。
      def changes_by_segment(rows)
        return {} if rows.empty?

        words = AiAudioTranscriptWord.where(ai_audio_job_id: @job.id, ai_audio_segment_id: rows.map(&:id)).where.not(group_leader_id: nil)
          .order(:origin_ms, :position).select(:id, :ai_audio_segment_id, :group_leader_id, :text, :corrected_text, :start_ms, :bound_start_ms).to_a
        words.group_by(&:group_leader_id).each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |(leader_id, group), result|
          leader = group.find { |word| word.id == leader_id }
          before = TranscriptWords.text(group)
          next if leader.nil? || leader.corrected_text.nil? || leader.corrected_text == before

          result[leader.ai_audio_segment_id] << { start_ms: leader.start_ms || leader.bound_start_ms, before: before, after: leader.corrected_text }
        end
      end

      # どの素材にも割り当てられなかった語。
      #   words    … この録音の語だが、素材を1つに決められなかったもの
      #   unplaced … まとめて送った要求で、どの録音の語かも決められなかったもの（要求に1回だけ残る）
      def unassigned
        words = @job.ai_audio_transcript_words.where(ai_audio_segment_id: nil).order(:origin_ms, :position)
        requests = AiAudioTranscriptionRequest.where(id: @job.ai_audio_transcription_batches.select(:ai_audio_transcription_request_id))
          .where("jsonb_array_length(unplaced) > 0").order(:id).pluck(:id, :unplaced)
        batches = @job.ai_audio_transcription_batches.ids
        unplaced = requests.flat_map do |id, items|
          items.select { |item| Array(item["batch_ids"]).intersect?(batches) }.map { |item| { request_key: "t#{id}", text: item["text"], batch_ids: item["batch_ids"] } }
        end
        { word_count: words.count, unplaced_count: unplaced.size, limit: UNASSIGNED_LIMIT,
          words: words.limit(UNASSIGNED_LIMIT).pluck(:text, :timing, :bound_start_ms, :bound_end_ms)
            .map { |text, timing, from, to| { text: text, timing: timing, bound_start_ms: from, bound_end_ms: to } },
          unplaced: unplaced.first(UNASSIGNED_LIMIT) }
      end
    end
  end
end
