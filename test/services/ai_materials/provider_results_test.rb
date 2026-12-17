require "test_helper"

class AiMaterialsProviderResultsTest < ActiveSupport::TestCase
  test "提案された名前は捨てずに、ファイル名に使える形へ整える" do
    review = AiMaterials::CollectionReview.new
    assert_equal "..／outside", review.send(:clean_name, "../outside")
    assert_equal "会議：議事録？", review.send(:clean_name, " 会議:議事録?\u0000 ")
    assert_nil review.send(:clean_name, " . ")
    assert_nil review.send(:clean_name, nil)
    assert_operator review.send(:clean_name, "あ" * 200).bytesize, :<=, 236
  end

  test "素材名は長さや文字種で拒否しない" do
    assert_equal "Weekly sync", AiMaterials::SegmentFilename.clean("Weekly sync")
    assert_equal "a" * 60, AiMaterials::SegmentFilename.clean("a" * 300)
    assert_equal "a b", AiMaterials::SegmentFilename.clean("a/b.mp3")
    assert_nil AiMaterials::SegmentFilename.clean(" / ")
  end

  test "区間の時刻は区間内に収め、空の区間だけを外す" do
    segments = AiMaterials::TranscriptionSegments.validate!([
      { "start" => -0.2, "end" => 1.0, "text" => "前" },
      { "start" => 1.0, "end" => 0.5, "text" => "逆" },
      { "start" => 1.5, "end" => 9.0, "text" => "後" },
      { "start" => 2.0, "end" => 2.0, "text" => " " }
    ], 3000)
    assert_equal [ [ 0, 1.0 ], [ 1.0, 1.0 ], [ 1.5, 3.0 ] ], segments.map { |segment| segment.values_at("start", "end") }
    assert_raises(AiMaterials::TranscriptionSegments::Invalid) do
      AiMaterials::TranscriptionSegments.validate!([ { "start" => "0", "end" => 1, "text" => "x" } ], 3000)
    end
  end
end
