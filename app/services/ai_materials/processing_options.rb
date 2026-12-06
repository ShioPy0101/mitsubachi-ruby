module AiMaterials
  module ProcessingOptions
    DEFAULTS = {
      "enabled" => false, "detection" => "silence", "transcription" => "none",
      "gemini" => false, "bitrate_kbps" => 96, "minimum_silence_ms" => 500,
      "noise_db" => -35, "padding_ms" => 150
    }.freeze
    MODELS = { "browser" => SegmentAnalyses::BROWSER_MODEL, "cloud" => UsageBudget::TRANSCRIPTION_MODEL }.freeze

    class Invalid < StandardError; end

    def self.for(organization)
      DEFAULTS.merge(organization.ai_material_tenant_setting&.processing_options || {})
    end

    def self.validate!(input)
      raise Invalid unless input.is_a?(Hash) && (input.keys - DEFAULTS.keys).empty?

      options = DEFAULTS.merge(input)
      unless [ true, false ].include?(options["enabled"]) && [ true, false ].include?(options["gemini"]) &&
          %w[silence browser_vad].include?(options["detection"]) && %w[none browser cloud].include?(options["transcription"]) &&
          (!options["gemini"] || options["transcription"] != "none") &&
          [ 64, 96, 128, 192 ].include?(options["bitrate_kbps"]) && options["bitrate_kbps"].is_a?(Integer) &&
          { "minimum_silence_ms" => 100..5000, "noise_db" => -80..-10, "padding_ms" => 0..1000 }.all? { |key, range| options[key].is_a?(Integer) && range.cover?(options[key]) }
        raise Invalid
      end

      options
    end

    def self.permits?(job, operation)
      current = self.for(job.organization)
      return false unless current.fetch("enabled")

      # 既存の手動解析ジョブには方式のスナップショットがない。保存済み素材の操作は維持する。
      options = job.processing_options
      return true unless options

      case operation
      when "transcription" then options["transcription"] == "cloud"
      when "browser_transcription" then options["transcription"] == "browser"
      when "summary" then options["gemini"]
      else false
      end
    end
  end
end
