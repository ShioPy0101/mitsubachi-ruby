require "test_helper"

class AiMaterials::TextAlignmentTest < ActiveSupport::TestCase
  test "置き換えと、文の終わりに加わった句読点を前の範囲に含めて取り出す" do
    alignment = AiMaterials::TextAlignment.new("つぎは鶴ガですお忘れ物のないように", "次は鶴ガです。お忘れ物のないように。")
    assert_equal "次は鶴ガです。", alignment.slice(0, 7)
    assert_equal "お忘れ物のないように。", alignment.slice(7, 17)
  end

  test "位置は前後の文字が対応するときだけ答え、違いに接する位置は決めない" do
    alignment = AiMaterials::TextAlignment.new("次は鶴ガです出口は右です", "次は敦賀です出口はです")
    assert_equal [ 0, 1, nil, nil, nil, 5, 6, 7, 8, nil, nil, 10, 11 ], (0..12).map { |position| alignment.position_of(position) }
  end

  test "隣り合う範囲をつなぐと、違いが多くても補正後の本文に戻る" do
    [ [ "", "" ], [ "あ", "" ], [ "あいう", "いうえ" ], [ "駅鶴駅鶴", "鶴駅駅" ], [ "あ" * 2000, "い" * 1500 ] ].each do |base, revised|
      alignment = AiMaterials::TextAlignment.new(base, revised)
      cut = base.size / 2
      expected = base.empty? ? "" : revised
      assert_equal expected, alignment.slice(0, cut) + alignment.slice(cut, base.size)
    end
  end
end
