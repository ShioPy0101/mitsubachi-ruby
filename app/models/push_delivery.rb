# 1つの処理の終わりを、1つの端末に知らせる記録。処理と端末の組で1行だけ作り、二重に送らないようにする。
class PushDelivery < ApplicationRecord
  # 配信元が受け取らないまま古くなった知らせは送らない。
  EXPIRES_IN = 1.day

  enum :state, { pending: "pending", delivered: "delivered", failed: "failed" }, prefix: true

  belongs_to :ai_audio_submission
  belongs_to :push_subscription

  scope :due, -> { state_pending.where(next_attempt_at: ..Time.current) }
end
