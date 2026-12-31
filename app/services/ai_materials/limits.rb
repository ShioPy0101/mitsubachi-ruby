module AiMaterials
  # AI素材整理の制約の正。利用者に効く値は Ruby が決め、Go にはジョブの claim、front には
  # organization_audio_preferences で渡す（値を取るためだけの通信は増やさない）。
  # - 運用中に変える4つの上限は ai_system_settings の1行に置く。
  # - 固定でよい値はここの定数にする。
  # - 提供元の入力制約・バッチの大きさ・内部 API の大きさ・リースなどの内部の値は、各コンポーネントに残す。
  module Limits
    # 1回の操作で選べる音声の数。
    DEFAULT_MAX_SOURCES = 20
    # 元音声の最大の長さ。Go はこれと自分の安全上の上限の小さいほうを使う。長い音声は Go が区間を
    # 何回かに分けて送るので、長さで1回の処理の負荷は増えない（5時間程度の録音に余裕を持たせた値）。
    DEFAULT_MAX_SOURCE_DURATION_MS = 6.hours.in_milliseconds.to_i
    # 1つの元音声から作る区間（素材）の最大数。話し言葉は40〜50秒に1区間ほどになるので、6時間で
    # 500件前後。全体補正・命名は1要求に収まらない録音を分けて送る。
    DEFAULT_MAX_SEGMENTS = 1_000
    # ブラウザで文字起こしする区間の最大の長さ。分割はこれより長い発話を切る（Go）。
    BROWSER_SEGMENT_MS = 299_000
    # ブラウザの文字起こし結果として受け付ける区間の長さと文字数。
    BROWSER_TRANSCRIPT_MS = 300_000
    MAX_TRANSCRIPT_CHARS = 12_000
    # 分割後の区間ファイル（Drive の項目）の大きさ。元音声とは別の内部の上限。
    MAX_SEGMENT_FILE_BYTES = 100.megabytes
    # 元音声の最大サイズ。ai_system_settings の行が無いときの値と、管理画面で入力できる範囲。
    DEFAULT_SOURCE_BYTES = 150.megabytes
    SOURCE_BYTES_RANGE = (1.megabyte..500.megabytes)

    # Go の安全上限は12時間・2,000区間、Gatewayの区間番号上限は1,000。
    SOURCE_COUNT_RANGE = (1..2_147_483_647)
    SOURCE_DURATION_RANGE = (1.hour.in_milliseconds.to_i..12.hours.in_milliseconds.to_i)
    SEGMENT_COUNT_RANGE = (1..1_000)
    COMPRESSION_THRESHOLD_RANGE = (0..80)
    # 文字起こしに送る音声で、離れた範囲の間に入れる無音の上限。下限は間隔に関係なく一律に入れていた長さで、
    # 選ぶとその動作になる。上限は Go が音声を作るときに受け付ける長さ（audio.MaximumPauseMS）。
    PAUSE_RANGE = (250..1_000)
    SETTING_RANGES = {
      max_source_bytes: SOURCE_BYTES_RANGE, max_sources: SOURCE_COUNT_RANGE,
      max_source_duration_ms: SOURCE_DURATION_RANGE, max_segments: SEGMENT_COUNT_RANGE,
      compression_threshold_db: COMPRESSION_THRESHOLD_RANGE,
      maximum_pause_ms: PAUSE_RANGE
    }.freeze

    def self.max_source_bytes
      AiSystemSetting.current.max_source_bytes
    end

    # 利用者の画面が入力の確認と案内に使う値。最終的な判定は Ruby が行う。
    def self.for_client
      AiSystemSetting.current.limits_json
    end

    def self.current_split_limits
      AiSystemSetting.current.split_settings_json.stringify_keys
    end

    # 分割を行う Go に claim で渡す値。
    def self.for_worker(browser_transcription:, split_limits: current_split_limits)
      limits = { "maximum_duration_ms" => split_limits.fetch("max_source_duration_ms"),
        "maximum_segments" => split_limits.fetch("max_segments"),
        "compression_enabled" => split_limits.fetch("compression_enabled"),
        "compression_threshold_db" => split_limits.fetch("compression_threshold_db") }
      limits["maximum_segment_ms"] = BROWSER_SEGMENT_MS if browser_transcription
      limits
    end
  end
end
