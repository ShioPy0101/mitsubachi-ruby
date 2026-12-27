require "test_helper"

module AiMaterials
  # 別々のメンバーの同時実行は、メンバーの行のロックでは直列にならない。実際の接続を分けて確かめる。
  class SubmissionQuotaConcurrencyTest < ActiveSupport::TestCase
    self.use_transactional_tests = false

    setup do
      suffix = SecureRandom.hex(4)
      policy = AiUsagePolicy.create!(name: "quota-#{suffix}", ai_enabled: true, transcription_method: "none", cloud_correction: false,
        batch_processing_enabled: true, usage_limits_enabled: true, batch_daily_submission_limit: 1)
      @organization = Organization.create!(name: "quota-#{suffix}", ai_usage_policy: policy)
      @memberships = Array.new(3) do |index|
        user = User.create!(email: "quota-#{suffix}-#{index}@example.com", password: SecureRandom.hex(16))
        @organization.organization_memberships.create!(user: user, role: :member, status: :active)
      end
    end

    teardown do
      AiAudioJob.where(organization: @organization).delete_all
      AiAudioSubmission.where(organization: @organization).delete_all
      DriveItem.where(organization_id: @organization.id).delete_all
      users = @memberships.map(&:user)
      policy = @organization.ai_usage_policy
      OrganizationMembership.where(organization: @organization).delete_all
      User.where(id: users.map(&:id)).delete_all
      Organization.where(id: @organization.id).delete_all
      AiUsagePolicy.where(id: policy.id).delete_all
    end

    test "同時に始めても上限を超えない" do
      assert_equal({ started: 1, refused: 2 }, together(@memberships.map { |membership| -> { start!(membership) } }).tally)
    end

    test "返した1回を、失敗した処理の再試行と新しい開始が同時に使っても上限を超えない" do
      submission = create_submission!(@memberships.first)
      source = DriveItem.create!(organization: @organization, owner_user: @memberships.first.user, name: "録音", item_type: :file, extension: "wav",
        storage_key: "#{SecureRandom.uuid}.wav", content_type: "audio/wav")
      job = AiAudioJob.create!(organization: @organization, organization_membership: @memberships.first, ai_audio_submission: submission,
        submission_id: submission.submission_id, source: source, state: "failed", error_code: "split_failed")
      assert_equal 0, SubmissionQuota.new(@organization).count

      retry_job = -> { AiAudioJob.transaction { resume!(job.id) } }
      results = together([ retry_job, *@memberships.last(2).map { |membership| -> { start!(membership) } } ])
      assert_equal({ started: 1, refused: 2 }, results.tally)
      # 別の接続の書き込みでは、この接続のクエリキャッシュは消えない。
      assert_equal 1, AiAudioSubmission.uncached { SubmissionQuota.new(@organization).count }
    end

    private

    # それぞれ別の接続で、同時に実行する。
    def together(actions)
      gate = Queue.new
      threads = actions.map do |action|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            gate.pop
            action.call
            :started
          rescue SubmissionQuota::Exceeded
            :refused
          end
        end
      end
      threads.size.times { gate << true }
      threads.map(&:value)
    end

    def start!(membership)
      AiAudioSubmission.transaction do
        SubmissionQuota.new(Organization.find(@organization.id)).admit!
        create_submission!(membership)
        sleep 0.02
      end
    end

    def resume!(job_id)
      job = AiAudioJob.lock.find(job_id)
      SubmissionQuota.readmit!(job)
      job.update!(state: "queued", error_code: nil)
      sleep 0.02
    end

    def create_submission!(membership)
      AiAudioSubmission.create!(organization_id: @organization.id, organization_membership_id: membership.id, submission_id: SecureRandom.uuid,
        processing_mode: "batch", started_at: Time.current, request_max_audio_ms: 1, request_max_recordings: 1, preparation_timeout_ms: 1)
    end
  end
end
