module AiMaterials
  module TranscriptionSegments
    class Invalid < StandardError; end

    def self.validate!(segments, duration_ms)
      return if segments.nil?

      unless segments.is_a?(Array) && segments.size <= 256 && segments.all? { |segment| valid?(segment, duration_ms / 1000.0) } &&
          segments.to_json.bytesize <= 32.kilobytes
        raise Invalid
      end
      segments
    end

    def self.valid?(segment, duration)
      return false unless segment.is_a?(Hash) && segment.keys.sort == %w[end start text]

      start, finish, text = segment.values_at("start", "end", "text")
      start.is_a?(Numeric) && finish.is_a?(Numeric) && start.between?(0, duration) &&
        finish.between?(start, duration) && text.is_a?(String) && text.length.between?(1, 12_000)
    end
    private_class_method :valid?
  end
end
