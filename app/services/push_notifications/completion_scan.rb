module PushNotifications
  # 終わった処理を見つけて、始めた本人の端末ごとに送信の記録を作る。
  class CompletionScan
    BATCH = 200

    def call
      AiMaterials::SubmissionCompletion.settled(AiAudioSubmission.awaiting_completion_notice)
        .order(:id).limit(BATCH).each { |submission| settle(submission) }
    end

    private

    def settle(submission)
      AiAudioSubmission.transaction do
        # 人のやり直しや、もう1つの確認と重なっても、終わったままのものを1度だけ扱う。
        locked = AiAudioSubmission.lock.find_by(id: submission.id, completion_notified_at: nil)
        next unless locked && AiMaterials::SubmissionCompletion.settled(AiAudioSubmission.where(id: locked.id)).exists?

        now = Time.current
        locked.update_columns(completion_notified_at: now)
        # 人が止めた処理は本人が知っているので知らせない。再開すると印が消え、終わったときに知らせる。
        next if AiMaterials::SubmissionProgress.for([ locked ]).dig(locked.id, :state) == "interrupted"

        subscriptions = PushSubscription.where(user_id: locked.organization_membership.user_id).pluck(:id)
        next if subscriptions.empty?

        # やり直した処理では、前回の記録を使ってもう一度送る。
        PushDelivery.upsert_all(
          subscriptions.map { |id| { ai_audio_submission_id: locked.id, push_subscription_id: id, state: "pending", attempts: 0, next_attempt_at: now, created_at: now } },
          unique_by: :idx_push_delivery_once, update_only: %i[state attempts next_attempt_at created_at]
        )
      end
    end
  end
end
