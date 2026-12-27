require "test_helper"
require Rails.root.join("db/migrate/20261228000100_add_ai_request_tracing")

class AddAiRequestTracingTest < ActiveSupport::TestCase
  test "保存済みの応答に書かれている値だけを写し、監査イベントの生成列は本文を含まない" do
    migration = AddAiRequestTracing.new
    organization = organizations(:one)
    unusable = ->(body) {
      AiAudioTranscriptionRequest.create!(organization: organization, batch_ids: [ 1 ], request_ms: 1, parts: [], outcome: "unusable",
        unusable: { provider_status: 200, failure_code: "provider_incomplete_transcription", body: body }).id
    }
    readable = unusable.call({ status: "incomplete", usage: { total_input_tokens: 89_971 }, steps: [ "本文" ] }.to_json)
    broken = unusable.call('{"status":"comp')
    event = AiAuditEvent.create!(event: "provider_post", operation: "collection_review",
      details: { stage: "text", provider_posts: [ { status: 200, gateway_request_id: "g", body: "送信本文", response: "生の応答" } ] }).id

    migration.suppress_messages do
      migration.migrate(:down)
      migration.migrate(:up)
    end
    [ AiAudioTranscriptionRequest, AiAuditEvent ].each(&:reset_column_information)

    base = { "provider_status" => 200, "failure_code" => "provider_incomplete_transcription" }
    assert_equal base.merge("provider_state" => "incomplete", "input_tokens" => 89_971), AiAudioTranscriptionRequest.find(readable).exchange
    assert_equal base, AiAudioTranscriptionRequest.find(broken).exchange
    saved = AiAuditEvent.find(event)
    assert_equal [ "g", [ { "status" => 200, "gateway_request_id" => "g" } ], { "stage" => "text" } ], saved.values_at(:gateway_request_id, :provider_calls, :outline)
    assert_equal "送信本文", saved.details.dig("provider_posts", 0, "body")
  ensure
    [ AiAudioTranscriptionRequest, AiAuditEvent, AiAudioSubmission ].each(&:reset_column_information)
  end
end
