# 通知を受け取る端末（ブラウザ）。1人で複数の端末を登録できる。
class PushSubscription < ApplicationRecord
  MAX_PER_USER = 20
  # 送信先の URL は利用者の端末から届く。任意の URL を許すと、サーバーから内部のネットワークへ要求を送らせることができるので、
  # ブラウザの配信元だけを許す。
  PUSH_SERVICES = /\A(?:fcm\.googleapis\.com|[a-z0-9-]+\.push\.services\.mozilla\.com|web\.push\.apple\.com|[a-z0-9-]+\.notify\.windows\.com)\z/

  belongs_to :user
  has_many :push_deliveries, dependent: :delete_all

  validates :endpoint, presence: true, uniqueness: true, length: { maximum: 2_000 }
  validate :endpoint_belongs_to_push_service
  validate :keys_can_encrypt

  # 同じ端末を別の利用者が登録したら、持ち主を替える。前の利用者への通知を、次の利用者に見せない。
  #
  # @return [PushSubscription] 保存できなければ errors を持つ
  def self.register(user, endpoint:, p256dh:, auth:)
    transaction do
      subscription = lock.find_or_initialize_by(endpoint: endpoint.to_s)
      subscription.push_deliveries.delete_all if subscription.persisted? && subscription.user_id != user.id
      next subscription unless subscription.update(user: user, p256dh: p256dh.to_s, auth: auth.to_s)

      # 登録し直すたびに URL が変わるブラウザでも、古い登録をため続けない。
      where(user: user).order(updated_at: :desc, id: :desc).offset(MAX_PER_USER).each(&:destroy!)
      subscription
    end
  rescue ActiveRecord::RecordNotUnique
    # 2つのタブが同時に登録した。もう一方の行を更新する。
    retry
  end

  def uri
    URI.parse(endpoint)
  rescue URI::InvalidURIError
    nil
  end

  private

  def endpoint_belongs_to_push_service
    target = uri
    return if target.is_a?(URI::HTTPS) && target.port == 443 && target.userinfo.nil? && PUSH_SERVICES.match?(target.host.to_s)

    errors.add(:endpoint, :invalid)
  end

  def keys_can_encrypt
    PushNotifications::MessageEncryption.public_point(PushNotifications::Vapid.decode(p256dh))
    return if PushNotifications::Vapid.decode(auth).bytesize == PushNotifications::MessageEncryption::AUTH_BYTES

    errors.add(:auth, :invalid)
  rescue PushNotifications::MessageEncryption::InvalidKey
    errors.add(:p256dh, :invalid)
  end
end
