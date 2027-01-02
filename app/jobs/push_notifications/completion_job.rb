module PushNotifications
  # 終わった処理を見つけ、送る時刻になった通知を送信のジョブに渡す。
  #
  # 送信のジョブは別の DB（キュー）に入るので、記録と一緒には確定できない。ここで毎回 DB の記録から拾い直すので、
  # 途中で止まっても失われない。
  class CompletionJob < ApplicationJob
    queue_as :default

    BATCH = 500
    # 渡したジョブが動くまで、次の実行で同じ記録を渡さない時間。
    CLAIM = 2.minutes

    def perform
      # 鍵を設定する前も印は付ける。後から設定したときに、昔の処理の知らせがまとめて届かないようにする。
      CompletionScan.new.call
      return unless Vapid.configured?

      PushDelivery.where(created_at: ...30.days.ago).delete_all
      PushDelivery.transaction do
        due = PushDelivery.due.order(:next_attempt_at).limit(BATCH).lock("FOR UPDATE SKIP LOCKED").ids
        PushDelivery.where(id: due).update_all(next_attempt_at: CLAIM.from_now)
        due
      end.each { |id| DeliveryJob.perform_later(id) }
    end
  end
end
