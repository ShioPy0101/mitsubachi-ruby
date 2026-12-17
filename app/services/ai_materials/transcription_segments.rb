module AiMaterials
  module TranscriptionSegments
    class Invalid < StandardError; end

    # Timestamps a worker reports for a transcript. A time slightly outside the
    # segment is moved inside it and a span without text is left out: they do
    # not make the transcript unusable. Only a list that is not a list of
    # timestamps, or beyond what the result API stores (256 spans, 32 KB), is
    # refused; the workers merge spans to stay within it.
    def self.validate!(segments, duration_ms)
      return if segments.nil?
      raise Invalid unless segments.is_a?(Array) && segments.size <= 256 && segments.all? { |segment| shape?(segment) }

      duration = duration_ms / 1000.0
      normalized = segments.filter_map do |segment|
        next if segment.fetch("text").strip.empty?

        start = segment.fetch("start").clamp(0, duration)
        segment.merge("start" => start, "end" => segment.fetch("end").clamp(start, duration))
      end
      raise Invalid if normalized.to_json.bytesize > 32.kilobytes

      normalized
    end

    def self.shape?(segment)
      segment.is_a?(Hash) && segment.keys.sort == %w[end start text] &&
        segment["start"].is_a?(Numeric) && segment["end"].is_a?(Numeric) && segment["text"].is_a?(String)
    end
    private_class_method :shape?
  end
end
