module AiMaterials
  # AI認識用の範囲。素材（区間ファイル）のうち文字起こしに送る部分を、素材の先頭からの ms の
  # [開始, 終了] で表す。Go が素材出力用の区間と同じ発話検出から作り、区間の公開と一緒に送る。
  # 発話の前後に BEFORE_MS / AFTER_MS だけ残し、それより長い間を除く（発話の速度は変えない）。
  # 素材の区間・ファイルには影響しない。
  module RecognitionRanges
    # 初期値。発話検出の1フレーム（96ms）より長く、語頭・語尾の弱い音を落とさない程度にする。
    # 実音源での評価に合わせて環境変数で変える。MITSUBACHI_AI_RECOGNITION_TRIM=0 で素材全体を送る。
    DEFAULT_BEFORE_MS = 150
    DEFAULT_AFTER_MS = 250
    MARGIN_RANGE = (0..2_000)

    class Invalid < StandardError; end

    # Go に claim で渡す値。無効なら何も渡さず、Go は素材全体を範囲にする。
    def self.split_options
      return {} if ENV["MITSUBACHI_AI_RECOGNITION_TRIM"] == "0"

      { "recognition_before_ms" => margin("MITSUBACHI_AI_RECOGNITION_BEFORE_MS", DEFAULT_BEFORE_MS),
        "recognition_after_ms" => margin("MITSUBACHI_AI_RECOGNITION_AFTER_MS", DEFAULT_AFTER_MS) }
    end

    def self.margin(name, default)
      value = Integer(ENV.fetch(name, default.to_s), exception: false)
      MARGIN_RANGE.cover?(value) ? value : default
    end
    private_class_method :margin

    # Go が送った1つの素材の範囲を確かめる。素材の中に、重ならず順に並んでいること。範囲は録音の上で決まるので、
    # 送るところの無い素材（空の配列）もある。
    def self.validate!(ranges, duration_ms)
      raise Invalid unless ranges.is_a?(Array) && duration_ms.is_a?(Integer) && duration_ms.positive?

      cursor = 0
      ranges.map do |range|
        unless range.is_a?(Array) && range.length == 2 && range.all?(Integer) &&
            range[0] >= cursor && range[1] > range[0] && range[1] <= duration_ms
          raise Invalid
        end

        cursor = range[1]
        range
      end
    end

    # 文字起こしに送る範囲。範囲を持たない（記録の無い）区間は素材全体。空の範囲は、録音の上で計画した要求で
    # 送る一括文字起こしでは送らない。素材ごとに送る文字起こしは素材全体を送る。
    def self.for(segment)
      ranges = segment.recognition_ranges
      whole = ranges.nil? || (ranges.empty? && !segment.ai_audio_job.batch_transcription?)
      whole ? [ [ 0, segment.end_ms - segment.start_ms ] ] : ranges
    end

    # 区間のファイルの中での範囲（命名のみの区間は元ファイルの中にある）。
    def self.in_file(segment)
      offset = segment.item_start_ms
      self.for(segment).map { |start_ms, end_ms| [ start_ms + offset, end_ms + offset ] }
    end

    def self.duration_ms(segment)
      self.for(segment).sum { |start_ms, end_ms| end_ms - start_ms }
    end
  end
end
