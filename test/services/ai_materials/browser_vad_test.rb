require "test_helper"

class AiMaterials::BrowserVadTest < ActiveSupport::TestCase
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
end
