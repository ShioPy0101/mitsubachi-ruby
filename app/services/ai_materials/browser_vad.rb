module AiMaterials
  module BrowserVad
    FIELDS = %w[schema_version method model duration_ms speech_ms segment_count segments source_sha256].sort.freeze
    # schema_version 2 は、同じ推論の 96ms ごとの発話フレーム（1フレーム1ビット、先頭が最上位ビット）を
    # voiced_frames（Base64）で加える。Go がここから AI認識用の範囲を作る。
    VERSIONS = { 1 => FIELDS, 2 => (FIELDS + %w[voiced_frames]).sort.freeze }.freeze
    FRAME_MS = 96

    class Invalid < StandardError; end

    def self.validate!(result, source, limits: Limits.current_split_limits)
      unless result.is_a?(Hash) && VERSIONS[result["schema_version"]] == result.keys.sort &&
          result["schema_version"].is_a?(Integer) && result["method"] == "browser" && result["model"] == "silero-vad-legacy" &&
          result["duration_ms"].is_a?(Integer) && result["duration_ms"].between?(1, limits.fetch("max_source_duration_ms")) &&
          result["segments"].is_a?(Array) && result["segments"].length <= limits.fetch("max_segments") &&
          result["segment_count"].eql?(result["segments"].length)
        raise Invalid
      end
      verify_source!(result, source)

      cursor = 0
      speech_ms = 0
      result["segments"].each do |range|
        unless range.is_a?(Array) && range.length == 2 && range.all?(Integer)
          raise Invalid
        end
        start_ms, end_ms = range
        raise Invalid unless start_ms >= cursor && end_ms > start_ms && end_ms <= result["duration_ms"]

        speech_ms += end_ms - start_ms
        cursor = end_ms
      end
      raise Invalid unless result["speech_ms"].eql?(speech_ms)

      verify_voiced_frames!(result) if result["schema_version"] == 2
      result
    end

    # 再標本化した音声から数えるので、丸めた長さより1フレーム多いことがある。
    def self.verify_voiced_frames!(result)
      encoded = result["voiced_frames"]
      raise Invalid unless encoded.is_a?(String)

      bytes = Base64.strict_decode64(encoded).bytesize
      frames = (result["duration_ms"] + FRAME_MS - 1) / FRAME_MS
      raise Invalid unless (bytes - (frames + 7) / 8).abs <= 1
    rescue ArgumentError
      raise Invalid
    end

    def self.verify_source!(result, source)
      sha = result["source_sha256"]
      unless sha.is_a?(String) && sha.match?(/\A[0-9a-f]{64}\z/) && source.file_hash == sha
        raise Invalid
      end
    end
  end
end
