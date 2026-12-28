require "test_helper"

class AiMaterials::MaterialBoundariesTest < ActiveSupport::TestCase
  Boundaries = AiMaterials::MaterialBoundaries

  test "尋ねる境界は Go の対象と、判断に必要な情報と、長さの上限だけで決まる" do
    left = Boundaries::Side.new(start_ms: 0, end_ms: 2_000, text: "次は鶴橋です。", transcribed: true)
    right = Boundaries::Side.new(start_ms: 3_000, end_ms: 4_000, text: "鶴橋です。", transcribed: true)
    withheld = ->(before = left, after = right, may_continue: true, missing: false) { Boundaries.withheld(before, after, may_continue: may_continue, missing: missing) }
    assert_nil withheld.(), "本文の語句では選ばない"
    assert_equal "not_eligible", withheld.(may_continue: false)
    assert_equal "transcription_unavailable", withheld.(left.with(transcribed: false))
    assert_equal "no_speech", withheld.(left, right.with(text: " "))
    assert_equal "transcript_missing", withheld.(missing: true)
    assert_nil withheld.(left, right.with(end_ms: 299_000))
    assert_equal "over_limit", withheld.(left, right.with(end_ms: 299_001))
  end

  test "続けて結合する境界は1つの組にまとめ、長さの上限を超えるところで分ける" do
    intervals = [ [ 0, 100_000 ], [ 101_000, 200_000 ], [ 201_000, 300_000 ], [ 301_000, 302_000 ] ]
    assert_equal [ [ [ 0 ], [ 1 ], [ 2 ], [ 3 ] ], [] ], Boundaries.group(intervals, [ false, false, false ])
    assert_equal [ [ [ 0, 1 ], [ 2, 3 ] ], [ 1 ] ], Boundaries.group(intervals, [ true, true, true ])
    assert_equal [ [ [ 0 ], [ 1, 2, 3 ] ], [] ], Boundaries.group(intervals, [ false, true, true ])
  end
end
