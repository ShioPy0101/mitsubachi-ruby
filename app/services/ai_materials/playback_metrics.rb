module AiMaterials
  module PlaybackMetrics
    def self.from(payload)
      return {} unless payload.is_a?(Hash)

      speed, before, after = payload.values_at("audio_speed", "speed_input_ms", "speed_output_ms")
      return {} unless speed.is_a?(Numeric) && speed.between?(1.0, 2.0) && before.is_a?(Integer) &&
        before.between?(1, 1_000_000_000) && after.is_a?(Integer) && after.between?(1, before)

      { audio_speed: speed, speed_input_ms: before, speed_output_ms: after,
        speed_reduction_percent: (100.0 * (before - after) / before).round(1) }
    end
  end
end
