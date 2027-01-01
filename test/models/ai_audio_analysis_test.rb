require "test_helper"

class AiAudioAnalysisTest < ActiveSupport::TestCase
  test "保存した要約のうち、決めた項目だけを返す" do
    analysis = AiAudioAnalysis.new(summary_state: "succeeded", summary: { "summary" => "駅の案内", "filename_title" => "東京", "unused" => [ "x" ] })

    assert_equal({ "summary" => "駅の案内", "filename_title" => "東京" }, analysis.result_json.fetch(:summary))
    assert_nil AiAudioAnalysis.new.result_json.fetch(:summary)
  end
end
