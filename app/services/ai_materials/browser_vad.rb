module AiMaterials
  module BrowserVad
    KEY = "audio_browser_vad"
    FIELDS = %w[schema_version method model duration_ms speech_ms segment_count segments source_sha256].sort.freeze
    MAX_DURATION_MS = 2.hours.in_milliseconds.to_i
    MAX_SEGMENTS = 100

    class Invalid < StandardError; end

    def self.validate!(result, source)
      unless result.is_a?(Hash) && result.keys.sort == FIELDS &&
          result["schema_version"].eql?(1) && result["method"] == "browser" && result["model"] == "silero-vad-legacy" &&
          result["duration_ms"].is_a?(Integer) && result["duration_ms"].between?(1, MAX_DURATION_MS) &&
          result["segments"].is_a?(Array) && result["segments"].length <= MAX_SEGMENTS &&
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

      result
    end

    def self.verify_source!(result, source)
      sha = result["source_sha256"]
      unless sha.is_a?(String) && sha.match?(/\A[0-9a-f]{64}\z/) && source.file_hash == sha
        raise Invalid
      end
    end
  end
end
