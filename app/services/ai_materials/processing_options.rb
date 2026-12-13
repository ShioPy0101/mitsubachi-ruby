module AiMaterials
  module ProcessingOptions
    DEFAULTS = {
      "enabled" => false, "detection" => "silence",
      "bitrate_kbps" => 96, "minimum_silence_ms" => 500,
      "noise_db" => -35, "padding_ms" => 150
    }.freeze

    class Invalid < StandardError; end

    def self.for(organization)
      DEFAULTS.merge(organization.ai_material_tenant_setting&.processing_options || {})
    end

    def self.validate!(input)
      raise Invalid unless input.is_a?(Hash) && (input.keys - DEFAULTS.keys).empty?

      options = DEFAULTS.merge(input)
      unless [ true, false ].include?(options["enabled"]) &&
          %w[silence browser_vad].include?(options["detection"]) &&
          [ 64, 96, 128, 192 ].include?(options["bitrate_kbps"]) && options["bitrate_kbps"].is_a?(Integer) &&
          { "minimum_silence_ms" => 100..5000, "noise_db" => -80..-10, "padding_ms" => 0..1000 }.all? { |key, range| options[key].is_a?(Integer) && range.cover?(options[key]) }
        raise Invalid
      end

      options
    end
  end
end
