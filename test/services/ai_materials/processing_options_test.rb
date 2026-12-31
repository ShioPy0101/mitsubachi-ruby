require "test_helper"

class AiMaterials::ProcessingOptionsTest < ActiveSupport::TestCase
  Policy = Struct.new(:options)

  test "既存フォルダへの振り分けは、固有名詞補正が有効な組織の、全体補正まで行う処理だけで受け付ける" do
    allowed = { "transcription" => "cloud", "gemini" => true, "proper_noun_correction" => true }
    full = { "scope" => "full", "mode" => "server", "model" => "auto", "folder_mode" => "existing" }
    assert_equal "existing", options(allowed, full)["folder_mode"]
    assert_equal true, options(allowed, full.merge("naming_only" => true))["naming_only"]
    [ [ allowed.except("proper_noun_correction"), full ], [ allowed, full.merge("scope" => "transcription") ],
      [ allowed, { "scope" => "split", "folder_mode" => "existing" } ], [ allowed, full.merge("routing" => true) ] ].each do |policy, input|
      assert_raises(AiMaterials::ProcessingOptions::Invalid, input.inspect) { options(policy, input) }
    end
  end

  private

  def options(policy, input) = AiMaterials::ProcessingOptions.for_run(Policy.new(policy), input)
end
