require "test_helper"

module AiMaterials
  class MaterialBoundariesTest < ActiveSupport::TestCase
    def judge(left, right, silence_ms: 1_200, transcribed: [ true, true ], lengths: [ 4_000, 4_000 ], **options)
      first = MaterialBoundaries::Side.new(start_ms: 0, end_ms: lengths[0], text: left, transcribed: transcribed[0])
      start = lengths[0] + silence_ms
      second = MaterialBoundaries::Side.new(start_ms: start, end_ms: start + lengths[1], text: right, transcribed: transcribed[1])
      MaterialBoundaries.judge(first, second, silence_ms: silence_ms, **options)
    end

    test "助詞で途切れた文の続きは、モデルに尋ねずに結合する" do
      [ [ "まもなく、2番線に", "電車がまいります。" ], [ "次は、", "大阪上本町です。" ], [ "この電車は", "奈良行きです。" ],
        [ "危険ですから黄色い線の内側へ", "お下がりください。" ] ].each do |left, right|
        assert_equal [ "merge", "dependent_tail" ], judge(left, right), "#{left} / #{right}"
      end
    end

    test "言い切った文の後の別の放送は、同じ話者・話題・駅名でもモデルに尋ねずに維持する" do
      [ [ "まもなく1番線に電車がまいります。", "まもなく2番線に電車がまいります。" ], [ "次は鶴橋です。", "鶴橋、鶴橋です。" ],
        [ "鶴橋に到着です", "鶴橋からは近鉄線です" ], [ "駆け込み乗車はおやめください", "ドアが閉まります" ],
        [ "ドアが閉まる。", "次は今里です。" ], [ "お忘れ物はございませんか？", "次は今里です。" ] ].each do |left, right|
        assert_equal "keep", judge(left, right).first, "#{left} / #{right}"
      end
    end

    test "句読点の疑わしい境界は、句読点だけで決めずに尋ねる" do
      assert_equal [ "ask", "punctuation_doubtful" ], judge("まもなく2番線に。", "電車がまいります。")
      assert_equal [ "ask", "noun_end" ], judge("次は鶴橋。", "鶴橋です。")
      assert_equal [ "ask", "no_sentence_end" ], judge("次は鶴橋", "鶴橋の次は今里に停まります。")
      assert_equal [ "ask", "continuation_head" ], judge("ホームが混み合います。", "ので、ご注意ください。")
      assert_equal [ "ask", "continuation_head" ], judge("次は鶴橋。", "です。")
    end

    test "時刻がずれているとき、間が長いとき、放送の始まりに見えるときは規則だけで結合しない" do
      uncertain = [ "ask", "dependent_tail_uncertain" ]
      assert_equal uncertain, judge("まもなく2番線に", "電車がまいります。", uncertain_times: true)
      assert_equal uncertain, judge("まもなく2番線に", "電車がまいります。", silence_ms: MaterialBoundaries::RULE_MERGE_SILENCE_MS + 1)
      assert_equal uncertain, judge("この電車は", "まもなく鶴橋に到着します。")
      assert_equal uncertain, judge("この電車は", "The next stop is Tsuruhashi.")
      assert_equal [ "ask", "no_sentence_end" ], judge("こんにちは", "鶴橋駅です。")
    end

    test "文字起こしが無い・欠けている・発話が無い境界と、長い間や長さの上限を超える境界は維持する" do
      assert_equal [ "keep", "transcription_unavailable" ], judge("次は", "鶴橋です。", transcribed: [ true, false ])
      assert_equal [ "keep", "transcript_missing" ], judge("次は", "鶴橋です。", missing: true)
      assert_equal [ "keep", "no_speech" ], judge("次は", "")
      assert_equal [ "keep", "long_silence" ], judge("次は", "鶴橋です。", silence_ms: MaterialBoundaries::MAX_SILENCE_MS + 1)
      assert_equal [ "keep", "over_limit" ], judge("次は", "鶴橋です。", lengths: [ 200_000, 100_000 ])
    end

    test "3つ以上に切れた文を1つにまとめ、長さの上限を超えるところでは結合しない" do
      intervals = [ [ 0, 1_000 ], [ 2_000, 3_000 ], [ 4_000, 5_000 ], [ 6_000, 7_000 ] ]
      assert_equal [ [ [ 0, 1, 2 ], [ 3 ] ], [] ], MaterialBoundaries.group(intervals, [ true, true, false ])
      long = [ [ 0, 150_000 ], [ 151_000, 290_000 ], [ 291_000, 310_000 ], [ 311_000, 320_000 ] ]
      assert_equal [ [ [ 0, 1 ], [ 2, 3 ] ], [ 1 ] ], MaterialBoundaries.group(long, [ true, true, true ])
      assert_equal [ [ [ 0 ] ], [] ], MaterialBoundaries.group([ [ 0, 1_000 ] ], [])
    end
  end
end
