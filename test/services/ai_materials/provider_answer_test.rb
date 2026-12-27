require "test_helper"

class AiMaterialsProviderAnswerTest < ActiveSupport::TestCase
  ANSWER = AiMaterials::ProviderAnswer

  test "文字起こしと文章生成の応答から、書かれている状態・トークン数・文章だけを読む" do
    transcription = ANSWER.parse({ status: "incomplete", usage: { total_input_tokens: 10, total_output_tokens: 20 },
      steps: [ { type: "thought", content: [ { type: "text", text: "考え" } ] }, { type: "model_output", content: [ { type: "text", text: "本" }, { type: "audio" }, { type: "text", text: "文" } ] } ] }.to_json)
    assert_equal({ "provider_state" => "incomplete", "input_tokens" => 10, "output_tokens" => 20 }, ANSWER.observed(transcription))
    assert_equal "本文", ANSWER.text(transcription)

    generated = ANSWER.parse({ candidates: [ { finishReason: "MAX_TOKENS", content: { parts: [ { text: "途中" } ] } } ], usageMetadata: { promptTokenCount: 3 } }.to_json)
    assert_equal({ "provider_state" => "MAX_TOKENS", "input_tokens" => 3 }, ANSWER.observed(generated))
    assert_equal "途中", ANSWER.text(generated)
  end

  test "読めない応答や知らない形の応答では、例外にも推測にもせず nil を返す" do
    [ "{\"status\":", "[1]", "", nil, "\xFF" ].each { |body| assert_nil ANSWER.parse(body), body.inspect }
    assert_equal({}, ANSWER.observed(nil))
    unknown = { "status" => "自由な 文章", "usage" => "x", "candidates" => "x", "steps" => [ 1, { "type" => "model_output", "content" => "x" } ] }
    assert_equal({}, ANSWER.observed(unknown))
    assert_equal "", ANSWER.text(unknown)
    assert_nil ANSWER.text({ "answers" => {} })
  end

  test "同じ文の繰り返しを、回数と全文に占める割合で数える" do
    summary = AiMaterials::Tracing::RepeatedText.summary("一つ目です。" + "同じ文です。" * 3 + "\n 同じ文です。終わり")
    assert_equal [ 6, 3 ], summary.values_at(:sentence_count, :distinct_sentence_count)
    assert_equal [ "同じ文です。", 4, 26, (26 * 100.0 / 35).round(2) ], summary[:repeated].sole.values_at(:text, :count, :characters, :share_percent)
    assert_empty AiMaterials::Tracing::RepeatedText.summary("違う。文。")[:repeated]
    assert_nil AiMaterials::Tracing::RepeatedText.summary(" \n")
  end
end
