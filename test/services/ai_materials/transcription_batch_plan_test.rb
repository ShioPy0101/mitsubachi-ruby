require "minitest/autorun"
require_relative "../../../app/services/ai_materials/transcription_batch_plan"
require_relative "../../../app/services/ai_materials/recognition_ranges"

class TranscriptionBatchPlanTest < Minitest::Test
  Segment = Struct.new(:id, :start_ms, :end_ms, :recognition_ranges, :item_start_ms) do
    def initialize(id, start_ms, end_ms, recognition_ranges = nil, item_start_ms = 0)
      super
    end
  end

  def test_next_fit_keeps_order_and_counts_the_padding
    items = [ Segment.new(3, 12, 412), Segment.new(1, 500, 850), Segment.new(2, 1_000, 1_325) ]
    batches = AiMaterials::TranscriptionBatchPlan.build(items, maximum_ms: 1_000)

    assert_equal [ 1_000, 325 ], batches.map { |batch| batch.fetch(:duration_ms) }
    assert_equal [ [ 3, 1 ], [ 2 ] ], batches.map { |batch| batch.fetch(:parts).map { |p| p.fetch(:segment_id) } }
    assert_equal [ 650, 1_000 ], batches.first.fetch(:parts).last.values_at(:start_ms, :end_ms)
  end

  def test_an_oversized_material_preserves_offsets_across_batches
    items = [ Segment.new(5, 10, 2_510), Segment.new(6, 3_000, 3_250) ]
    batches = AiMaterials::TranscriptionBatchPlan.build(items, maximum_ms: 1_000)

    assert_equal [ 1_000, 1_000, 1_000 ], batches.map { |batch| batch.fetch(:duration_ms) }
    chunks = batches.flat_map { |batch| batch.fetch(:parts) }.select { |part| part.fetch(:segment_id) == 5 }
    assert_equal [ [ 0, 1_000 ], [ 1_000, 2_000 ], [ 2_000, 2_500 ] ],
      chunks.map { |part| part.values_at(:source_start_ms, :source_end_ms) }
  end

  def test_default_limit_stays_strictly_below_an_hour
    batches = AiMaterials::TranscriptionBatchPlan.build([ Segment.new(1, 0, 3_600_000) ])

    assert_equal 2, batches.length
    assert batches.all? { |batch| batch.fetch(:duration_ms) < 3_600_000 }
    assert_equal 3_600_000, batches.sum { |batch| batch.fetch(:duration_ms) }
  end

  def test_recognition_ranges_follow_each_other_and_only_materials_are_padded
    items = [ Segment.new(1, 0, 5_000, [ [ 100, 600 ], [ 3_000, 3_400 ] ]), Segment.new(2, 6_000, 6_500) ]
    batches = AiMaterials::TranscriptionBatchPlan.build(items, maximum_ms: 10_000)

    assert_equal [ [ 1, 0, 500, 100, 600 ], [ 1, 500, 900, 3_000, 3_400 ], [ 2, 1_150, 1_650, 0, 500 ] ],
      batches.sole.fetch(:parts).map { |part| part.values_at(:segment_id, :start_ms, :end_ms, :source_start_ms, :source_end_ms) }
    assert_equal 1_650, batches.sole.fetch(:duration_ms)
  end

  def test_ranges_of_a_naming_only_segment_point_into_the_source
    items = [ Segment.new(1, 5_000, 9_000, [ [ 100, 600 ] ], 5_000) ]
    part = AiMaterials::TranscriptionBatchPlan.build(items, maximum_ms: 10_000).sole.fetch(:parts).sole

    assert_equal [ 0, 500, 5_100, 5_600 ], part.values_at(:start_ms, :end_ms, :source_start_ms, :source_end_ms)
  end
end
