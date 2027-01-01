module AiMaterials
  # 文字起こしの語の保存。プロバイダーから得た値と Mitsubachi が導いた値を分けて持ち、どの語も捨てない。
  # 素材への帰属は語の時刻（timed）か、ありうる範囲（bound）が1つの素材に収まるときだけ決め、
  # 決まらない語は素材を持たないまま録音の語として残す。
  module TranscriptWords
    class Invalid < StandardError; end

    TIMINGS = %w[timed unordered outside untimed].freeze
    MAX_WORDS = 100_000

    module_function

    # 一括文字起こしの1バッチの語（Go の結果の words）を保存し直す。
    def store_batch!(batch, words, time_basis:)
      job = batch.ai_audio_job
      window = [ batch.parts.first.fetch("source_start_ms"), batch.parts.last.fetch("source_end_ms") ]
      rows = validate_batch!(words, batch.parts, window)
      segments = job.ai_audio_segments.order(:start_ms).pluck(:id, :start_ms, :end_ms)
      now = Time.current
      AiAudioTranscriptWord.where(ai_audio_transcription_batch_id: batch.id).delete_all
      rows = rows.each_with_index.map do |word, index|
        segment, attribution = attribute(word, segments)
        word.merge(ai_audio_job_id: job.id, ai_audio_transcription_batch_id: batch.id, origin_ms: window.first, position: index + 1,
          time_basis: time_basis, ai_audio_segment_id: segment, attribution: attribution, created_at: now, updated_at: now)
      end
      AiAudioTranscriptWord.insert_all!(rows) if rows.any?
    end

    # 素材ごとの文字起こし（ブラウザ・旧経路）の語。時刻は素材の先頭からの秒で報告され、
    # 報告した側で補正済みのことがあるので reported。推定（estimated）の時刻は時刻として扱わない。
    def store_material!(analysis)
      segment = analysis.ai_audio_segment
      now = Time.current
      rows = Array(analysis.transcription_segments).each_with_index.filter_map do |item, index|
        text = item["text"]
        next unless text.is_a?(String)

        start_ms = seconds(item["start"])&.+(segment.start_ms)
        end_ms = seconds(item["end"])&.+(segment.start_ms)
        timing = if item["estimated"] == true || start_ms.nil?
          "untimed"
        elsif start_ms >= segment.start_ms && start_ms <= segment.end_ms
          "timed"
        else
          "outside"
        end
        end_ms = nil unless timing == "timed" && end_ms && end_ms >= start_ms && end_ms <= segment.end_ms
        start_ms = nil unless timing == "timed"
        { ai_audio_job_id: segment.ai_audio_job_id, ai_audio_analysis_id: analysis.id, origin_ms: segment.start_ms, position: index + 1,
          text: text, timing: timing, time_basis: "reported", start_ms: start_ms, end_ms: end_ms,
          bound_start_ms: start_ms || segment.start_ms, bound_end_ms: end_ms || start_ms || segment.end_ms,
          ai_audio_segment_id: segment.id, attribution: "producer", created_at: now, updated_at: now }
      end
      AiAudioTranscriptWord.where(ai_audio_analysis_id: analysis.id).delete_all
      AiAudioTranscriptWord.insert_all!(rows) if rows.any?
    end

    # 素材の文（解析の transcription・全体補正の単位）に使う語。素材に帰属した語と、帰属の決まらない語のうち
    # ありうる範囲の中央がこの素材にあるもの。後者は表示のための割り当てで、語の帰属は変えない。
    def display_words(segment)
      AiAudioTranscriptWord.where(ai_audio_job_id: segment.ai_audio_job_id)
        .where("ai_audio_segment_id = :id OR (ai_audio_segment_id IS NULL AND (bound_start_ms + bound_end_ms) / 2 >= :start AND " \
          "((bound_start_ms + bound_end_ms) / 2 < :end OR (:last AND (bound_start_ms + bound_end_ms) / 2 = :end)))",
          id: segment.id, start: segment.start_ms, end: segment.end_ms, last: last_segment?(segment))
        .order(:origin_ms, :position)
    end

    def text(words)
      join(words.map(&:text))
    end

    # アクセント記号の付くラテン文字（é など）を含む。全角英字は含まない。
    LATIN = "A-Za-z0-9\u00C0-\u00D6\u00D8-\u00F6\u00F8-\u024F"
    JOINT_LEFT = /[#{LATIN}][,.;:!?)]?\z/
    JOINT_RIGHT = /\A[#{LATIN}(]/

    # 語・単位をつなぐ。英数字（とその後の半角の句読点）と英数字が空白なしで接するところにだけ空白を入れる。
    def join(texts)
      concat(texts).strip
    end

    # join と同じで、両端の空白を残す。語が自分で持つ空白は、さらに前後とつなぐまで消さない。
    def concat(texts)
      texts.inject(+"") do |text, piece|
        text.match?(JOINT_LEFT) && piece.match?(JOINT_RIGHT) && !text.match?(/[0-9][.,]\z/) ? text << " " << piece : text << piece
      end
    end

    # 時刻の分かる語はその時刻のある素材（境目は後ろの素材）、分からない語はありうる範囲が1つの素材に収まるときその素材。
    def attribute(word, segments)
      if (start_ms = word[:start_ms])
        found = segments.find { |_id, from, to| start_ms >= from && start_ms < to } ||
          segments.find { |_id, _from, to| start_ms == to && to == segments.last[2] }
        return [ found.first, "time" ] if found
      end
      from, to = word.values_at(:bound_start_ms, :bound_end_ms)
      overlapping = segments.select { |_id, start, finish| from == to ? from >= start && from < finish : from < finish && to > start }
      overlapping.size == 1 ? [ overlapping.first.first, "bounds" ] : [ nil, nil ]
    end

    def validate_batch!(words, parts, window)
      raise Invalid unless words.is_a?(Array) && words.size <= MAX_WORDS

      ranges = parts.map { |part| part.values_at("source_start_ms", "source_end_ms") }
      words.each_with_index.map do |word, index|
        raise Invalid unless word.is_a?(Hash) && word["index"].eql?(index) && word["text"].is_a?(String) && TIMINGS.include?(word["timing"])

        language = word["language"]
        raise Invalid unless language.nil? || (language.is_a?(String) && language.match?(/\A[a-zA-Z0-9-]{1,32}\z/))

        provider = word.values_at("provider_start_ms", "provider_end_ms")
        raise Invalid unless provider.all? { |value| value.nil? || value.is_a?(Integer) }

        start_ms, end_ms, bound_start, bound_end = word.values_at("start_ms", "end_ms", "bound_start_ms", "bound_end_ms")
        timed = word["timing"] == "timed"
        unless [ bound_start, bound_end ].all?(Integer) && bound_start >= window.first && bound_end >= bound_start && bound_end <= window.last &&
            (timed ? start_ms.is_a?(Integer) && ranges.any? { |from, to| start_ms >= from && start_ms <= to } : start_ms.nil? && end_ms.nil?) &&
            (end_ms.nil? || (end_ms.is_a?(Integer) && end_ms >= start_ms && end_ms <= window.last))
          raise Invalid
        end

        { text: word["text"], language: language, provider_start_ms: provider[0], provider_end_ms: provider[1],
          timing_unreadable: word["timing_unreadable"] == true, timing: word["timing"], start_ms: start_ms, end_ms: end_ms,
          bound_start_ms: bound_start, bound_end_ms: bound_end }
      end
    end

    def merge_ranges(ranges)
      ranges.sort.each_with_object([]) do |(start_ms, end_ms), merged|
        if merged.any? && start_ms <= merged.last.last
          merged.last[1] = [ merged.last.last, end_ms ].max
        else
          merged << [ start_ms, end_ms ]
        end
      end
    end

    def seconds(value)
      (value * 1000).round if value.is_a?(Numeric) && value.finite? && value >= 0
    end

    def last_segment?(segment)
      !AiAudioSegment.where(ai_audio_job_id: segment.ai_audio_job_id).where("start_ms >= ?", segment.end_ms).exists?
    end
  end
end
