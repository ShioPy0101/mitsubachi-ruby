require "test_helper"

# Go が計画した要求の検証（BatchTranscription.plan!）。DB は使わない。
class AiMaterials::BatchPlanTest < ActiveSupport::TestCase
  Segment = Struct.new(:id, :start_ms, :end_ms)

  # 元音声で gap だけ離れた2つの範囲を、pause の無音を挟んで送る計画。
  def plan(gap, pause)
    second = 1_000 + pause
    [ { "duration_ms" => second + 500, "parts" => [
      { "start_ms" => 0, "end_ms" => 1_000, "source_start_ms" => 0, "source_end_ms" => 1_000 },
      { "start_ms" => second, "end_ms" => second + 500, "source_start_ms" => 1_000 + gap, "source_end_ms" => 1_500 + gap } ] } ]
  end

  def check(gap, pause, maximum = 1_000)
    AiMaterials::BatchTranscription.plan!(plan(gap, pause), [ Segment.new(1, 0, 100_000) ], maximum_pause_ms: maximum)
  end

  test "元の間隔を上限まで保つ計画を受け付ける" do
    [ [ 0, 0 ], [ 249, 0 ], [ 250, 250 ], [ 600, 600 ], [ 999, 999 ], [ 1_000, 1_000 ], [ 1_001, 1_000 ], [ 68_000, 1_000 ] ].each do |gap, pause|
      assert_equal 1_500 + pause, check(gap, pause).sole[:duration_ms], "#{gap}ms の間に #{pause}ms"
    end
  end

  test "ジョブの上限を超える無音は受け付けない" do
    assert_equal 2_100, check(68_000, 600, 600).sole[:duration_ms]
    [ [ 1_000, 600 ], [ 600, 250 ] ].each do |pause, maximum|
      assert_raises(AiMaterials::BatchTranscription::InvalidResult) { check(68_000, pause, maximum) }
    end
  end

  test "上限を知らない Go の、一律に250msを入れる計画も受け付ける" do
    [ 250, 600, 1_000, 68_000 ].each { |gap| assert_equal 1_750, check(gap, 250).sole[:duration_ms], "#{gap}ms の間" }
  end

  test "元音声と合わない長さの無音は受け付けない" do
    [ [ 249, 249 ], [ 249, 250 ], [ 600, 100 ], [ 600, 500 ], [ 600, 601 ], [ 600, 1_000 ], [ 68_000, 999 ], [ 68_000, 1_001 ], [ 68_000, 68_000 ] ].each do |gap, pause|
      assert_raises(AiMaterials::BatchTranscription::InvalidResult, "#{gap}ms の間に #{pause}ms") { check(gap, pause) }
    end
  end

  test "最初の範囲の前には無音を入れない" do
    late = plan(600, 600)
    late.first["parts"].each { |part| part["start_ms"] += 250; part["end_ms"] += 250 }
    late.first["duration_ms"] += 250
    assert_raises(AiMaterials::BatchTranscription::InvalidResult) { AiMaterials::BatchTranscription.plan!(late, [ Segment.new(1, 0, 100_000) ], maximum_pause_ms: 1_000) }
  end
end
