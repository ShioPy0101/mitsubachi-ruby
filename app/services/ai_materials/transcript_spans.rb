module AiMaterials
  module TranscriptSpans
    module_function

    # Every received span is stored, so that the text of the transcript is
    # never lost from the rows the sentences are built from. A span whose
    # time is a point (zero length) keeps that point as 1 ms; one whose time
    # lies outside its material is kept at the nearest edge and marked
    # estimated, since its time is then not known. The legacy JSON also keeps
    # its full data for the existing transcription/correction APIs.
    def replace!(analysis, complete:)
      segment = analysis.ai_audio_segment
      origin_delta = segment.start_ms - segment.item_start_ms
      now = Time.current
      uncapped = complete
      rows = Array(analysis.transcription_segments).each_with_index.filter_map do |span, index|
        ranges = span.fetch("source_ranges", nil)
        ranges = [ [ segment.item_start_ms + (span.fetch("start") * 1000).round,
          segment.item_start_ms + (span.fetch("end") * 1000).round ] ] if ranges.blank?
        original = ranges.map { |start_ms, end_ms| [ start_ms + origin_delta, end_ms + origin_delta ] }
        inside = original.all? { |start_ms, end_ms| start_ms >= segment.start_ms && end_ms <= segment.end_ms && end_ms >= start_ms }
        original = within(original, segment)
        estimated = span["estimated"] == true || !inside
        complete = false if estimated
        { ai_audio_analysis_id: analysis.id, position: index + 1, group_position: nil,
          start_ms: original.first.first, end_ms: original.last.last, raw_text: span.fetch("text"),
          source_ranges: original, precision: estimated ? "estimated" : (uncapped ? "timed" : "legacy"), created_at: now, updated_at: now }
      end
      complete &&= normalized(rows.pluck(:raw_text).join) == normalized(analysis.transcription.to_s)
      analysis.ai_audio_transcript_spans.delete_all
      AiAudioTranscriptSpan.insert_all!(rows) if rows.any?
      analysis.update!(timed_spans_complete: complete)
    end

    # Ranges clipped to the material, at least 1 ms long in all.
    def within(ranges, segment)
      clipped = ranges.filter_map do |start_ms, end_ms|
        start_ms = start_ms.clamp(segment.start_ms, segment.end_ms)
        end_ms = end_ms.clamp(start_ms, segment.end_ms)
        [ start_ms, end_ms ] if end_ms > start_ms
      end
      return merge_ranges(clipped) if clipped.any?

      point = ranges.first.first.clamp(segment.start_ms, segment.end_ms - 1)
      [ [ point, point + 1 ] ]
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

    # Preserve raw rows and their stable IDs. A replacement crossing several
    # rows groups them for display and selection, without inventing new times.
    # When the raw text cannot be matched to all timed rows, leave the raw
    # rows available and keep the corrected transcript on the analysis.
    # breaks: the rows (numbered from 1) where the review starts a sentence.
    # Sentences only group whole timed rows; a row is never cut, so no time
    # is invented and the raw rows stay as they are.
    def correct!(analysis, corrected, changes: nil, breaks: nil)
      spans = analysis.ai_audio_transcript_spans.order(:position).to_a
      return if spans.empty?
      base = analysis.transcription.to_s
      sentences = sentence_ranges(breaks, spans.size)
      corrected = base if !(corrected.is_a?(String) && corrected.present?) && sentences
      return unless corrected.is_a?(String) && corrected.present?

      offsets = text_offsets(base, spans)
      return unless offsets
      edits = replacement_offsets(base, corrected, changes)
      return unless edits

      groups = spans.each_index.map { |index| [ index, index ] }
      edits.each do |start, finish, _text|
        first = offsets.index { |_left, right| right > start } || offsets.size - 1
        last = offsets.rindex { |left, _right| left < finish } || first
        related = groups.select { |left, right| left <= [ first, last ].max && right >= first }
        next if related.empty?
        groups -= related
        groups << [ related.map(&:first).min, related.map(&:last).max ]
      end
      sentences&.each do |first, last|
        related = groups.select { |left, right| left <= last && right >= first }
        groups -= related
        groups << [ related.map(&:first).min, related.map(&:last).max ]
      end
      analysis.ai_audio_transcript_spans.update_all(group_position: nil, corrected_text: nil)
      groups.sort.each do |first, last|
        left, right = offsets[first].first, offsets[last].last
        text = base[left...right].dup
        edits.reverse_each do |start, finish, replacement|
          next unless start >= left && finish <= right && (start < right || last == spans.size - 1)
          text[start - left...finish - left] = replacement
        end
        members = spans[first..last]
        analysis.ai_audio_transcript_spans.where(id: members.map(&:id)).update_all(group_position: members.first.position)
        members.first.update!(corrected_text: text.strip)
      end
    end

    def sentence_ranges(breaks, size)
      return unless breaks.is_a?(Array) && breaks.any?
      return unless breaks.all? { |unit| unit.is_a?(Integer) && unit.between?(2, size) } && breaks.each_cons(2).all? { |a, b| a < b }

      starts = [ 0 ] + breaks.map { |unit| unit - 1 }
      starts.zip(starts.drop(1).map { |start| start - 1 } + [ size - 1 ])
    end

    def text_offsets(base, spans)
      starts = []
      cursor = 0
      spans.each do |span|
        text = span.raw_text.strip
        found = base.index(text, cursor)
        return unless found && base[cursor...found].strip.empty?
        starts << found
        cursor = found + text.length
      end
      return unless base[cursor..].strip.empty?
      starts[0] = 0
      starts.each_with_index.map { |start, index| [ start, starts[index + 1] || base.length ] }
    end

    def replacement_offsets(base, corrected, changes)
      return [] if base == corrected
      if changes.is_a?(Array) && changes.any?
        result = +""
        cursor = 0
        edits = []
        changes.each do |change|
          break unless change.is_a?(Hash)
          before, after = change.values_at("before", "after")
          break unless before.is_a?(String) && before.present? && after.is_a?(String)
          found = base.index(before, cursor)
          break unless found && !base.index(before, found + before.length)
          result << base[cursor...found] << after
          cursor = found + before.length
          edits << [ found, cursor, after ]
        end
        return edits if edits.size == changes.size && result + base[cursor..] == corrected
      end
      # A provider that returns corrected text without offsets may change a
      # whole phrase. Keep its entire affected raw interval together.
      left = 0
      max = [ base.length, corrected.length ].min
      left += 1 while left < max && base[left] == corrected[left]
      suffix = 0
      suffix += 1 while suffix < max - left && base[-suffix - 1] == corrected[-suffix - 1]
      [ [ left, base.length - suffix, corrected[left...corrected.length - suffix] ] ]
    end

    def normalized(text)
      text.gsub(/[[:space:]]+/, "")
    end
  end
end
