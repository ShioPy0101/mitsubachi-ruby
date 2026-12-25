require "test_helper"

module AiMaterials
  # 別々のメンバーの同時実行は、メンバーの行のロックでは直列にならない。実際の接続を分けて確かめる。
  class SubmissionQuotaConcurrencyTest < ActiveSupport::TestCase
    self.use_transactional_tests = false

    setup do
      suffix = SecureRandom.hex(4)
      policy = AiUsagePolicy.create!(name: "quota-#{suffix}", ai_enabled: true, transcription_method: "none", cloud_correction: false,
        batch_processing_enabled: true, usage_limits_enabled: true, batch_daily_submission_limit: 2)
      @organization = Organization.create!(name: "quota-#{suffix}", ai_usage_policy: policy)
      @memberships = Array.new(6) do |index|
        user = User.create!(email: "quota-#{suffix}-#{index}@example.com", password: SecureRandom.hex(16))
        @organization.organization_memberships.create!(user: user, role: :member, status: :active)
      end
    end

    teardown do
      AiAudioSubmission.where(organization: @organization).delete_all
      users = @memberships.map(&:user)
      policy = @organization.ai_usage_policy
      OrganizationMembership.where(organization: @organization).delete_all
      User.where(id: users.map(&:id)).delete_all
      Organization.where(id: @organization.id).delete_all
      AiUsagePolicy.where(id: policy.id).delete_all
    end

    test "同時に始めても上限を超えない" do
      gate = Queue.new
      threads = @memberships.map do |membership|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            gate.pop
            AiAudioSubmission.transaction do
              SubmissionQuota.new(Organization.find(@organization.id)).admit!
              AiAudioSubmission.create!(organization_id: @organization.id, organization_membership_id: membership.id, submission_id: SecureRandom.uuid,
                processing_mode: "batch", started_at: Time.current, request_max_audio_ms: 1, request_max_recordings: 1, preparation_timeout_ms: 1)
              sleep 0.02
            end
            :started
          rescue SubmissionQuota::Exceeded
            :refused
          end
        end
      end
      threads.size.times { gate << true }
      assert_equal({ started: 2, refused: 4 }, threads.map(&:value).tally)
    end
  end
end
