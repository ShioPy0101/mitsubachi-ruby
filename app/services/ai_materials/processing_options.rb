module AiMaterials
  module ProcessingOptions
    DEFAULTS = {
      "enabled" => false, "detection" => "silence", "transcription" => "none",
      "gemini" => false, "bitrate_kbps" => 96, "minimum_silence_ms" => 500,
      "noise_db" => -35, "padding_ms" => 150
    }.freeze
    # 利用許可・文字起こし方式・クラウド補正は AI利用ポリシーが決める。組織ごとの設定に残るのは音声処理の調整値だけ。
    POLICY_KEYS = %w[enabled transcription gemini].freeze
    MODELS = { "browser" => SegmentAnalyses::BROWSER_MODEL, "cloud" => UsageBudget::TRANSCRIPTION_MODEL }.freeze

    class Invalid < StandardError; end

    def self.for(organization)
      tuning = (organization.ai_material_tenant_setting&.processing_options || {}).except(*POLICY_KEYS)
      DEFAULTS.merge(tuning).merge(organization.ai_usage_policy.processing_options)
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
      raise Invalid if input.key?("folder_mode") && (!%w[none original ai].include?(folder_mode) || routing)
      raise Invalid if folder_mode == "ai" && scope != "full"
      raise Invalid if naming_only && (routing || (scope == "split" && folder_mode.nil?))
      options = options.merge("folder_mode" => folder_mode) if folder_mode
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
