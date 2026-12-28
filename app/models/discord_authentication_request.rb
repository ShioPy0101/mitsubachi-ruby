# Discord での認証を始めてから、認可画面から戻るまでの途中の状態。一度だけ使える。
class DiscordAuthenticationRequest < ApplicationRecord
  TTL = 10.minutes
  VERIFIER_CIPHER = "aes-256-gcm"
  VERIFIER_SALT = "mitsubachi discord authentication code verifier"

  # 使用した要求から取り出した値。
  Consumed = Data.define(:code_verifier, :organization_signup_link_id, :user_id, :referral_route)

  belongs_to :organization_signup_link, optional: true
  # アカウント連携を始めた利用者。登録とログインでは nil。
  belongs_to :user, optional: true

  scope :expired, ->(now = Time.current) { where(expires_at: ..now) }

  # @return [String] 認証を始めたブラウザの Cookie にだけ置く ID。DB には残らない
  def self.issue!(state:, code_verifier:, organization_signup_link: nil, user: nil, referral_route: nil)
    token = SecureRandom.urlsafe_base64(32)
    create!(token_digest: digest(token), state_digest: digest(state), code_verifier_ciphertext: encryptor.encrypt_and_sign(code_verifier),
      organization_signup_link: organization_signup_link, user: user, referral_route: referral_route, expires_at: TTL.from_now)
    token
  end

  # 使用済みにして値を取り出す。行をロックして確定するので、同じ Cookie の再送や同時の送信では1件だけが受け取れる。
  # state が違う場合も使用済みにし、同じ要求で state を試し続けられないようにする。
  #
  # Discord との通信の前に、ほかのトランザクションの外で呼ぶこと。後の失敗で使用済みの記録まで取り消されると、一度きりにならない。
  #
  # @return [Consumed, nil] 無い・期限切れ・使用済み・state の不一致なら nil
  def self.consume!(token:, state:)
    return unless token.is_a?(String) && state.is_a?(String)

    transaction do
      request = lock.find_by(token_digest: digest(token))
      next if request.nil? || request.used_at? || request.expires_at <= Time.current

      code_verifier = encryptor.decrypt_and_verify(request.code_verifier_ciphertext)
      request.update!(used_at: Time.current, code_verifier_ciphertext: nil)
      next unless ActiveSupport::SecurityUtils.secure_compare(request.state_digest, digest(state))

      Consumed.new(code_verifier: code_verifier, organization_signup_link_id: request.organization_signup_link_id, user_id: request.user_id,
        referral_route: request.referral_route)
    end
  end

  def self.digest(value)
    Digest::SHA256.hexdigest(value)
  end

  def self.encryptor
    ActiveSupport::MessageEncryptor.new(Rails.application.key_generator.generate_key(VERIFIER_SALT, 32), cipher: VERIFIER_CIPHER)
  end
  private_class_method :digest, :encryptor
end
