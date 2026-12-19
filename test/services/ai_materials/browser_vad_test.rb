require "test_helper"

class AiMaterials::BrowserVadTest < ActiveSupport::TestCase
  test "accepts speech near the end of a 45-minute recording" do
    duration = 45.minutes.in_milliseconds.to_i
    data = {
      "schema_version" => 1, "method" => "browser", "model" => "silero-vad-legacy",
      "duration_ms" => duration, "speech_ms" => 500, "segment_count" => 1,
      "segments" => [ [ duration - 500, duration ] ], "source_sha256" => "a" * 64
    }

    assert_equal data, AiMaterials::BrowserVad.validate!(data, Struct.new(:file_hash).new("a" * 64))
  end

  test "validates speech against the same source version" do
    data = {
      "schema_version" => 1, "method" => "browser", "model" => "silero-vad-legacy",
      "duration_ms" => 1000, "speech_ms" => 500, "segment_count" => 2,
      "segments" => [ [ 100, 300 ], [ 600, 900 ] ], "source_sha256" => "a" * 64
    }
    source = Struct.new(:file_hash).new("a" * 64)

    assert_equal data, AiMaterials::BrowserVad.validate!(data, source)
    assert_raises(AiMaterials::BrowserVad::Invalid) do
      AiMaterials::BrowserVad.validate!(data.merge("speech_ms" => 750), source)
    end
    assert_raises(AiMaterials::BrowserVad::Invalid) do
      AiMaterials::BrowserVad.validate!(data.merge("segments" => [ [ 100, 300 ], [ 200, 500 ] ]), source)
    end
    assert_raises(AiMaterials::BrowserVad::Invalid) do
      AiMaterials::BrowserVad.validate!(data, Struct.new(:file_hash).new("b" * 64))
    end
  end

  test "accepts a 6-hour recording with 1,000 segments and refuses longer or more" do
    source = Struct.new(:file_hash).new("a" * 64)
    duration = AiMaterials::Limits::DEFAULT_MAX_SOURCE_DURATION_MS
    build = lambda do |count, length|
      segments = Array.new(count) { |index| [ index * 20_000, index * 20_000 + 10_000 ] }
      { "schema_version" => 1, "method" => "browser", "model" => "silero-vad-legacy", "duration_ms" => length,
        "speech_ms" => count * 10_000, "segment_count" => count, "segments" => segments, "source_sha256" => "a" * 64 }
    end

    assert_equal 6.hours.in_milliseconds, duration
    assert AiMaterials::BrowserVad.validate!(build.call(1_000, duration), source)
    assert_raises(AiMaterials::BrowserVad::Invalid) { AiMaterials::BrowserVad.validate!(build.call(1_001, duration), source) }
    assert_raises(AiMaterials::BrowserVad::Invalid) { AiMaterials::BrowserVad.validate!(build.call(1, duration + 1), source) }
  end
end
