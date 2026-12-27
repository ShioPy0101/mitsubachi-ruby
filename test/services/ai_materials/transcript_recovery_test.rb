require "test_helper"

class TranscriptRecoveryTest < ActiveSupport::TestCase
  Recovery = AiMaterials::TranscriptRecovery
  Segment = Struct.new(:start_ms, :end_ms)

  REPETITION = { "first_index" => 10, "last_index" => 129, "pattern" => %w[次は 終点 です], "repeats" => 41, "removed_words" => 120,
    "timed_words" => 120, "short_words" => 118, "reasons" => [ "short_words" ], "provider_start_ms" => 2_000, "provider_end_ms" => 2_120, "batches" => [ 0, 1 ] }.freeze

  test "要求の記録はバッチの位置をidに直して残す" do
    saved = Recovery.request({ "provider_state" => "incomplete", "pieces_before" => 140, "pieces_after" => 20, "repetitions" => [ REPETITION ],
      "batches" => [ { "batch" => 0, "words" => 20, "status" => "partial", "reasons" => [ "repetition" ], "missing" => [ { "start_ms" => 2_000, "end_ms" => 9_000 } ], "gaps" => [ 3 ] },
        { "batch" => 1, "words" => 0, "status" => "missing", "reasons" => %w[repetition provider_incomplete] } ] }, [ 71, 72 ])

    assert_equal [ "incomplete", 140, 20 ], saved.values_at("provider_state", "pieces_before", "pieces_after")
    assert_equal [ REPETITION.except("batches").merge("batch_ids" => [ 71, 72 ]) ], saved["repetitions"]
    assert_equal [ { "batch_id" => 71, "words" => 20, "status" => "partial", "reasons" => [ "repetition" ], "missing" => [ [ 2_000, 9_000 ] ] },
      { "batch_id" => 72, "words" => 0, "status" => "missing", "reasons" => %w[repetition provider_incomplete], "missing" => [] } ], saved["batches"]
  end

  test "形の合わない記録は、答えの保存を妨げずに捨てる" do
    [ nil, "x", [], {}, { "repetitions" => {}, "batches" => [] } ].each { |value| assert_nil Recovery.request(value, [ 1 ]) }
    saved = Recovery.request({ "provider_state" => "a b", "repetitions" => [ 1, REPETITION.except("repeats"), REPETITION.merge("batches" => [ 0, 9, -1, "0" ]) ],
      "batches" => [ { "batch" => 5, "status" => "partial" }, { "batch" => 0, "status" => "unknown" } ] }, [ 71 ])
    assert_equal [ [ 71 ] ], saved["repetitions"].pluck("batch_ids")
    assert_equal [ [], false ], [ saved["batches"], saved.key?("provider_state") ]

    assert_nil Recovery.batch({ "status" => "other" })
    assert_equal({ "status" => "partial", "reasons" => [], "missing" => [ [ 1, 2 ] ], "gaps" => [ 4 ] },
      Recovery.batch({ "status" => "partial", "reasons" => [ "NO WAY", 1 ], "gaps" => [ 0, "2", 4 ],
        "missing" => [ { "start_ms" => 1, "end_ms" => 2 }, { "start_ms" => 5, "end_ms" => 5 }, { "start_ms" => "1", "end_ms" => 2 }, nil ] }))
  end

  test "素材の欠けは、語の終わりのずれ程度では示さない" do
    segment = Segment.new(10_000, 20_000)
    assert Recovery.missing?(segment, [ [ 15_000, 90_000 ] ])
    assert Recovery.missing?(segment, [ [ 9_000, 10_600 ], [ 19_500, 30_000 ] ]), "離れた欠けは合わせて数える"
    assert_not Recovery.missing?(segment, [ [ 19_700, 90_000 ] ])
    assert_not Recovery.missing?(segment, [ [ 0, 10_000 ], [ 20_000, 30_000 ] ])
    assert_not Recovery.missing?(segment, [])
    assert Recovery.missing?(Segment.new(0, 600), [ [ 0, 600 ] ]), "短い素材は半分で判断する"
  end
end
