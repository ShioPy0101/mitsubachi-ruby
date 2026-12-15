module AiMaterials
  module TranscriptionBatchPlan
    # Leave one second for MP3 frame rounding and keep gaps sample-aligned.
    MAXIMUM_MS = 3_599_000
    PADDING_MS = 250

    def self.build(segments, maximum_ms: MAXIMUM_MS)
      pack(segments.map { |segment| [ segment.id, 0, segment.end_ms - segment.start_ms ] }, maximum_ms)
    end

    def self.repack(parts, maximum_ms)
      pack(parts.map { |part| part.values_at("segment_id", "source_start_ms", "source_end_ms") }, maximum_ms)
    end

    def self.pack(slices, maximum_ms)
      raise ArgumentError, "invalid batch duration" unless maximum_ms.between?(1_000, MAXIMUM_MS)

      batches = []
      parts = []
      duration = 0

      slices.each do |segment_id, offset, source_end|
        raise ArgumentError, "invalid segment duration" unless source_end > offset

        while offset < source_end
          length = [ source_end - offset, maximum_ms ].min
          padding = parts.empty? || parts.last.fetch(:segment_id) == segment_id ? 0 : PADDING_MS
          if duration + padding + length > maximum_ms
            batches << { duration_ms: duration, parts: parts }
            parts = []
            duration = 0
            padding = 0
          end
          start = duration + padding
          duration = start + length
          parts << { segment_id: segment_id, start_ms: start, end_ms: duration,
            source_start_ms: offset, source_end_ms: offset + length }
          offset += length
        end
      end

      batches << { duration_ms: duration, parts: parts } if parts.any?
      batches
    end
    private_class_method :pack
  end
end
