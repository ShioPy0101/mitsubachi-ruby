require "test_helper"
require Rails.root.join("db/migrate/20261228000200_add_ai_answer_retention")

class AddAiAnswerRetentionTest < ActiveSupport::TestCase
  test "保存済みの使えなかった応答に書かれている状態だけを写し、読めない応答には何も足さない" do
    migration = AddAiAnswerRetention.new
    refused = ->(body) { AiAuditEvent.create!(event: "provider_response", operation: "collection_review", details: { stage: "text", provider_response: body }) }
    cut, stateless, broken = [ { candidates: [ { finishReason: "MAX_TOKENS" } ] }.to_json, "{}", "{" ].map { refused.call(it) }
    migration.suppress_messages do
      migration.migrate(:down)
      migration.migrate(:up)
    end
    assert_equal [ "MAX_TOKENS", nil, nil ], [ cut, stateless, broken ].map { it.reload.outline["provider_state"] }
    assert_equal [ nil, true, nil ], [ cut, stateless, broken ].map { it.outline["provider_state_absent"] }
    assert_equal "{", broken.details["provider_response"]
  ensure
    AiAudioTranscriptionRequest.reset_column_information
  end
end
