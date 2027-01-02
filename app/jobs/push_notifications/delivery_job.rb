module PushNotifications
  # 1台の端末に1通送る。失敗したときの次の時刻は記録に残し、CompletionJob がもう一度渡す。
  class DeliveryJob < ApplicationJob
    queue_as :default

    MAX_ATTEMPTS = 5
    MAX_RETRY_AFTER = 1.hour

    def perform(id, client: nil)
      PushDelivery.transaction do
        # キューが詰まって同じ記録が2つのジョブに渡っても、先のジョブが送り終えるまで待ち、二重に送らない。
        delivery = PushDelivery.lock.state_pending.find_by(id: id)
        deliver(delivery, client) if delivery
      end
    end

    private

    def deliver(delivery, client)
      message = CompletionMessage.new(delivery.ai_audio_submission)
      return delivery.state_failed! if delivery.created_at < PushDelivery::EXPIRES_IN.ago || !deliverable?(delivery, message)

      record(delivery, (client || Client.new).deliver(delivery.push_subscription, message.to_h))
    end

    # 待つ間に、端末の持ち主が替わることもある。
    def deliverable?(delivery, message)
      delivery.push_subscription.user_id == delivery.ai_audio_submission.organization_membership.user_id && message.permitted?
    end

    def record(delivery, result)
      # 送信先の URL は、知っていれば使えてしまうのでログに出さない。
      Rails.logger.info({ event: "push_delivery.#{result.status}", push_delivery_id: delivery.id, code: result.code, attempts: delivery.attempts + 1 }.to_json)
      case result.status
      when "delivered" then delivery.update!(state: "delivered", attempts: delivery.attempts + 1)
      # 通知を止めた端末や、消したアプリ。記録も一緒に消える。
      when "gone" then delivery.push_subscription.destroy!
      when "retry" then retry_later(delivery, result.retry_after)
      else delivery.update!(state: "failed", attempts: delivery.attempts + 1)
      end
    end

    def retry_later(delivery, retry_after)
      attempts = delivery.attempts + 1
      return delivery.update!(state: "failed", attempts: attempts) if attempts >= MAX_ATTEMPTS

      wait = [ [ retry_after.to_i, 30 * 2**attempts ].max, MAX_RETRY_AFTER.to_i ].min
      delivery.update!(attempts: attempts, next_attempt_at: wait.seconds.from_now)
    end
  end
end
