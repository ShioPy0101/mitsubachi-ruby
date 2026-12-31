module AiMaterials
  module ProcessingOptions
    DEFAULTS = {
      "enabled" => false, "detection" => "silence", "transcription" => "none",
      "gemini" => false, "bitrate_kbps" => 96, "minimum_silence_ms" => 500,
      "noise_db" => -35, "padding_ms" => 150
    }.freeze
    SPLIT_DEFAULTS = DEFAULTS.except("enabled", "transcription", "gemini").freeze
    MODELS = { "browser" => SegmentAnalyses::BROWSER_MODEL, "cloud" => UsageBudget::TRANSCRIPTION_MODEL }.freeze

    # 新しいフォルダを作らない folder_mode。none は元音声の隣、existing は内容に合う既存のフォルダに置く（AutoPlacement）。
    FOLDERLESS_MODES = %w[none existing].freeze

    class Invalid < StandardError; end

    def self.for(organization)
      organization.ai_usage_policy.processing_options
    end

    # 内容に合う既存のフォルダを選べる設定か。選ぶのは固有名詞補正と同じ意思決定モデルなので、その許可に従う。
    def self.places_by_content?(options)
      options["gemini"] == true && options["proper_noun_correction"] == true
    end

    def self.validate_split_settings!(input)
      raise Invalid unless input.is_a?(Hash) && (input.keys - SPLIT_DEFAULTS.keys).empty?

      options = SPLIT_DEFAULTS.merge(input)
      unless %w[silence browser_vad].include?(options["detection"]) &&
          [ 64, 96, 128, 192 ].include?(options["bitrate_kbps"]) && options["bitrate_kbps"].is_a?(Integer) &&
          { "minimum_silence_ms" => 100..5000, "noise_db" => -80..-10, "padding_ms" => 0..1000 }.all? { |key, range| options[key].is_a?(Integer) && range.cover?(options[key]) }
        raise Invalid
      end

      options
    end

    def self.for_run(policy, input)
      options = policy.options
      return options if input.nil?
      raise Invalid unless input.is_a?(Hash) && (input.keys - %w[scope mode model routing naming_only keep_names folder_mode]).empty?

      scope = input.fetch("scope", nil)
      mode = input.fetch("mode", nil)
      model = input.fetch("model", nil)
      routing = input.fetch("routing", false)
      # 命名のみ：素材を切り出さず、元ファイルの名前だけを変える。文字起こしだけにも使え、振り分けはしない。
      naming_only = input.fetch("naming_only", false)
      # 名前の維持：全体補正の結果でファイル・フォルダの名前を変えない。指定がなければ従来どおり変える。
      keep_names = input.fetch("keep_names", false)
      raise Invalid unless %w[split transcription full].include?(scope) && [ true, false ].include?(routing) &&
        [ true, false ].include?(naming_only) && [ true, false ].include?(keep_names)
      raise Invalid if routing && scope != "full"
      raise Invalid if keep_names && scope != "full"
      folder_mode = input["folder_mode"]
      raise Invalid if input.key?("folder_mode") && (!%w[none original ai existing].include?(folder_mode) || routing)
      raise Invalid if folder_mode == "ai" && scope != "full"
      raise Invalid if folder_mode == "existing" && !(scope == "full" && places_by_content?(options))
      raise Invalid if naming_only && (routing || (scope == "split" && folder_mode.nil?))
      options = options.merge("folder_mode" => folder_mode) if folder_mode
      # 固有名詞補正と、それに相乗りする自動タグ付与は、クラウド補正まで行う実行の後段としてだけ動く。
      options = options.except("proper_noun_correction", "auto_tagging") unless scope == "full"
      if scope == "split"
        raise Invalid unless mode.nil? && model.nil?
        return options.merge("transcription" => "none", "gemini" => false).merge(naming_only ? { "naming_only" => true, "detection" => "silence" } : {})
      end

      transcription = { "standard" => "browser", "fast" => "browser", "server" => "cloud" }[mode]
      models = { "standard" => %w[auto small medium], "fast" => %w[auto small medium large], "server" => %w[auto] }
      raise Invalid unless transcription && transcription == options["transcription"] && models.fetch(mode).include?(model)
      raise Invalid if scope == "full" && !options["gemini"]

      options = options.merge("gemini" => scope == "full", "mode" => mode, "model" => model, "routing" => routing)
      options = options.merge("naming_only" => true) if naming_only
      keep_names ? options.merge("keep_names" => true) : options
    end

    def self.permits?(job, operation)
      return false unless job.organization.ai_usage_policy.ai_enabled

      current = self.for(job.organization)

      # 既存の手動解析ジョブには方式のスナップショットがない。保存済み素材の操作は維持する。
      options = job.processing_options
      return true unless options

      case operation
      when "transcription" then current["transcription"] == "cloud" && options["transcription"] == "cloud"
      when "browser_transcription" then current["transcription"] == "browser" && options["transcription"] == "browser"
      when "summary" then current["gemini"] && current["transcription"] == options["transcription"] && options["gemini"]
      else false
      end
    end
  end
end
