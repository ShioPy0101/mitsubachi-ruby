module AiMaterials
  module TranscriptionSegments
    class Invalid < StandardError; end

    # Timestamps a worker reports for a transcript. A time slightly outside the
    # segment is moved inside it and a span without text is left out: they do
    # not make the transcript unusable. Only a list that is not a list of
    # timestamps, with an invalid shape, is
    # refused. All valid timed spans are retained.
    def self.validate!(segments, duration_ms)
      return if segments.nil?
      raise Invalid unless segments.is_a?(Array) && segments.all? { |segment| shape?(segment) }

      duration = duration_ms / 1000.0
      normalized = segments.filter_map do |segment|
        next if segment.fetch("text").strip.empty?

        start = segment.fetch("start").clamp(0, duration)
        segment.merge("start" => start, "end" => segment.fetch("end").clamp(start, duration))
      end
      normalized
    end

    def self.shape?(segment)
      segment.is_a?(Hash) && (segment.keys - %w[start end text source_ranges estimated]).empty? &&
        %w[start end text].all? { |key| segment.key?(key) } &&
        (!segment.key?("estimated") || [ true, false ].include?(segment["estimated"])) &&
        (!segment.key?("source_ranges") || valid_ranges?(segment["source_ranges"])) &&
        segment["start"].is_a?(Numeric) && segment["start"].finite? && segment["end"].is_a?(Numeric) && segment["end"].finite? && segment["text"].is_a?(String)
    end
    def self.valid_ranges?(ranges)
      ranges.is_a?(Array) && ranges.all? { |range| range.is_a?(Array) && range.size == 2 && range.all?(Integer) && range[0] >= 0 && range[1] > range[0] }
    end
    private_class_method :shape?, :valid_ranges?
  end
end
