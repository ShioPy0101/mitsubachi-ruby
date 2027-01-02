require "test_helper"
require Rails.root.join("db/migrate/20261226000200_create_ai_audio_submissions")

class CreateAiAudioSubmissionsTest < ActiveSupport::TestCase
  test "既存のジョブを送信IDごとにドライブ統合型の親へまとめる" do
    migration = CreateAiAudioSubmissions.new
    organization = organizations(:one)
    membership = users(:one).active_membership_for(organization)
    shared = SecureRandom.uuid
    ids = [ shared, shared, SecureRandom.uuid ].map.with_index do |submission_id, index|
      source = organization.drive_items.create!(name: "録音#{index}", owner_user: users(:one), item_type: :directory)
      AiAudioJob.create!(organization: organization, organization_membership: membership, source: source,
        submission_id: submission_id, state: "completed", created_at: Time.utc(2026, 12, 1 + index)).id
    end

    # 実際の巻き戻しと同じく、この表を参照する後の migration の表から消す。
    ApplicationRecord.connection.drop_table(:push_deliveries)
    migration.suppress_messages do
      migration.down
      migration.up
    end
    [ AiAudioJob, AiAudioSubmission ].each(&:reset_column_information)

    first, second, third = AiAudioJob.find(ids).sort_by(&:id)
    assert_equal first.ai_audio_submission, second.ai_audio_submission
    assert_not_equal first.ai_audio_submission, third.ai_audio_submission
    assert_equal [ "drive", Time.utc(2026, 12, 1), shared, organization.id ],
      first.ai_audio_submission.values_at(:processing_mode, :started_at, :submission_id, :organization_id)
  ensure
    [ AiAudioJob, AiAudioSubmission ].each(&:reset_column_information)
  end
end
