require "test_helper"

class AiMaterials::ReviewSentencesTest < ActiveSupport::TestCase
  WORDS = %w[次は 来日、 来日 です。 出口は 右側 です。 お降りの 方は ご注意 ください。].freeze
  SENTENCES = %w[次は来日、来日です。 出口は右側です。 お降りの方はご注意ください。].freeze

  test "文の始まりの語と文の途中の語を、句読点によらず本文の照合で決める" do
    expected = [ nil, false, false, false, true, false, false, true, false, false, false ]
    assert_equal expected, starts(SENTENCES)
    assert_equal expected, starts(SENTENCES.map { |sentence| sentence.delete("、。") })
    assert_equal expected, starts(SENTENCES, WORDS.map { |word| word.delete("、。") })
    # 句読点の後も同じ文だという答えは、文の途中になる。
    assert_equal [ nil, false, false, false, false, false, false, true, false, false, false ],
      starts([ SENTENCES.first(2).join, SENTENCES.last ])
  end

  test "固有名詞の補正や語尾の違いがあっても、前後の文字が対応する区切りは使う" do
    assert_equal [ nil, nil, nil, nil, true, false, nil, true, false, false, false ],
      starts(%w[次は敦賀、敦賀です。 出口は右側になります。 お降りの方はご注意ください。])
  end

  test "落とした文・重ねた文・入れ替えた文のまわりは決めず、誤った区切りを作らない" do
    correct = starts(SENTENCES)
    answers = [ SENTENCES.first(1), SENTENCES.last(2), SENTENCES.values_at(0, 2), SENTENCES.values_at(0, 1, 1, 2),
      SENTENCES.values_at(1, 0, 2), [ SENTENCES[0], "関係のない文です。" ], [ "まったく別の話。" ] ]
    answers.each do |sentences|
      starts(sentences).zip(correct).each_with_index do |(mark, expected), index|
        assert_includes [ nil, expected ], mark, "#{sentences} の #{index} 番目の語"
      end
    end
  end

  test "同じ文の繰り返しを減らした答えでは、どの回かを決めない" do
    assert_equal [ nil, true, true ], starts(%w[はい。 はい。 はい。], %w[はい。 はい。 はい。])
    assert_equal [ nil, nil, nil ], starts(%w[はい。 はい。], %w[はい。 はい。 はい。])
  end

  test "語の途中にある区切りと、本文の無い答えは使わない" do
    assert_equal [ nil, false ], starts(%w[次は鶴 橋です。], %w[次は 鶴橋です。])
    assert_equal [ nil, nil ], starts([ "。", "" ], %w[次は 鶴橋です。])
  end

  private

  def starts(sentences, words = WORDS)
    AiMaterials::ReviewSentences.starts(words, sentences)
  end
end
