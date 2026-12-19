require "test_helper"

class AiMaterials::AudioMetricsTest < ActiveSupport::TestCase
  test "Go が報告した圧縮段階の値は、形が正しいときだけ記録する" do
    valid = { "stages" => %w[pauses], "input_ms" => 4000, "pauses_removed_ms" => 800, "stationary_removed_ms" => 0, "analysis_ms" => 25 }
    assert_equal({ input_ms: 4000, pauses_removed_ms: 800, stationary_removed_ms: 0, analysis_ms: 25, stages: %w[pauses] },
      AiMaterials::AudioMetrics.reported_split({ "compression" => valid }.to_json)[:compression])

    [ valid.merge("stages" => %w[speedup]), valid.merge("stages" => "pauses"), valid.merge("pauses_removed_ms" => -1),
      valid.merge("analysis_ms" => 1.5), valid.except("input_ms") ].each do |invalid|
      assert_nil AiMaterials::AudioMetrics.reported_split({ "compression" => invalid })[:compression], invalid.inspect
    end
  end
end
