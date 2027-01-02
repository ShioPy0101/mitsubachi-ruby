require "test_helper"

module PushNotifications
  class CompletionJobTest < ActiveJob::TestCase
    # 外部と通信せず、送ろうとした中身を記録する。
    class FakeClient
      attr_reader :messages

      def initialize(*results)
        @results = results
        @messages = []
      end

      def deliver(_subscription, message)
        @messages << message
        Client::Result.new(*(@results.shift || [ "delivered", "201", nil ]))
      end
    end

    setup do
      @organization = organizations(:one)
      @actor = users(:one)
      @membership = @actor.active_membership_for(@organization)
      configure_ai!(@organization, { "enabled" => true })
      @submission = create_submission!
      @job = create_job!(@submission)
      @phone = subscribe(@actor, "phone")
    end

    test "終わった処理を、始めた本人のすべての端末に1度だけ知らせる" do
      laptop = subscribe(@actor, "laptop")
      subscribe(users(:two), "other")
      assert_enqueued_jobs(2, only: DeliveryJob) { scan }
      assert_equal [ @phone.id, laptop.id ].sort, PushDelivery.pluck(:push_subscription_id).sort
      assert_no_enqueued_jobs(only: DeliveryJob) { 2.times { scan } }

      client = FakeClient.new
      PushDelivery.ids.each { |id| 2.times { DeliveryJob.perform_now(id, client: client) } }
      assert_equal 2, client.messages.size
      assert_equal [ "delivered" ], PushDelivery.distinct.pluck(:state)
      message = client.messages.first
      assert_equal({ type: "ai_completed", outcome: "completed", path: "/organizations/#{@organization.id}/drive", tag: "ai-#{@submission.id}" }, message)
    end

    test "途中の処理は知らせず、やり直した処理は終わったときにもう一度知らせる" do
      @job.update!(state: "running")
      scan
      assert_nil @submission.reload.completion_notified_at

      @job.update!(state: "failed")
      scan
      client = FakeClient.new
      DeliveryJob.perform_now(PushDelivery.sole.id, client: client)
      assert_equal "failed", client.messages.sole[:outcome]

      @job.update!(state: "queued")
      @job.await_completion_notice!
      scan
      assert PushDelivery.sole.state_delivered?
      @job.update!(state: "completed")
      scan
      assert PushDelivery.sole.state_pending?
    end

    test "一括処理型は処理の画面を、ドライブ統合型は素材を保存したフォルダを開く" do
      folder = @organization.drive_items.create!(name: "素材", owner_user: @actor, item_type: :directory)
      @job.update!(output_folder: folder)
      assert_equal "/organizations/#{@organization.id}/drive/folder/#{folder.id}", CompletionMessage.new(@submission).to_h[:path]
      create_job!(@submission)
      assert_equal "/organizations/#{@organization.id}/drive", CompletionMessage.new(@submission.reload).to_h[:path]

      batch = create_submission!(processing_mode: "batch", request_max_audio_ms: 1, request_max_recordings: 1, preparation_timeout_ms: 1)
      assert_equal "/organizations/#{@organization.id}/ai-batch?submission=#{batch.id}", CompletionMessage.new(batch).to_h[:path]
    end

    test "終わるまでの間に権限を失った利用者には送らない" do
      revocations = {
        "組織の所属" => -> { @membership.update_columns(status: OrganizationMembership.statuses.fetch("suspended")) },
        "利用者の停止" => -> { @actor.update_columns(suspended_at: Time.current) },
        "端末の持ち主" => -> { PushSubscription.where(id: @phone.id).update_all(user_id: users(:two).id) }
      }
      revocations.each do |name, revoke|
        ApplicationRecord.transaction(requires_new: true) do
          scan
          revoke.call
          client = FakeClient.new
          DeliveryJob.perform_now(PushDelivery.sole.id, client: client)
          assert_empty client.messages, name
          assert PushDelivery.sole.state_failed?, name
          raise ActiveRecord::Rollback
        end
        [ @membership, @actor, @submission ].each(&:reload)
      end
    end

    test "無効になった端末の登録を消し、一時的な失敗は間をあけて送り直す" do
      scan
      id = PushDelivery.sole.id
      client = FakeClient.new([ "retry", "503", 300 ], *Array.new(4) { [ "retry", "503", nil ] })
      freeze_time do
        DeliveryJob.perform_now(id, client: client)
        assert_equal [ "pending", 1, 300.seconds.from_now ], PushDelivery.sole.values_at(:state, :attempts, :next_attempt_at)
      end
      assert_no_enqueued_jobs(only: DeliveryJob) { scan }
      travel 6.minutes do
        assert_enqueued_jobs(1, only: DeliveryJob) { scan }
      end
      4.times { DeliveryJob.perform_now(id, client: client) }
      assert PushDelivery.sole.state_failed?

      PushDelivery.sole.update!(state: "pending")
      DeliveryJob.perform_now(id, client: FakeClient.new([ "gone", "410", nil ]))
      assert_not PushSubscription.exists?(@phone.id)
      assert_equal 0, PushDelivery.count
    end

    test "鍵を設定していない間は送らず、後で設定しても昔の処理は知らせない" do
      @phone.destroy!
      CompletionJob.perform_now
      assert @submission.reload.completion_notified_at
      subscribe(@actor, "phone")
      assert_no_enqueued_jobs(only: DeliveryJob) { scan }
    end

    private

    def scan = with_vapid { CompletionJob.perform_now }

    def subscribe(user, device)
      PushSubscription.register(user, **push_subscription_attributes(endpoint: "https://fcm.googleapis.com/fcm/send/#{device}"))
    end

    def create_submission!(processing_mode: "drive", **attributes)
      AiAudioSubmission.create!(organization: @organization, organization_membership: @membership, submission_id: SecureRandom.uuid, processing_mode: processing_mode, started_at: Time.current, **attributes)
    end

    def create_job!(submission)
      source = @organization.drive_items.create!(name: SecureRandom.hex(8), owner_user: @actor, item_type: :file,
        extension: "wav", storage_key: "#{SecureRandom.uuid}.wav", content_type: "audio/wav")
      AiAudioJob.create!(organization: @organization, organization_membership: @membership, source: source, state: "completed",
        submission_id: submission.submission_id, ai_audio_submission: submission, processing_options: { "transcription" => "none" })
    end
  end
end
