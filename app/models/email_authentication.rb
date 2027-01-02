class EmailAuthentication < ApplicationRecord
  PURPOSES = %w[registration login discord_link].freeze
  DELIVERY_TOKEN_CIPHER = "aes-256-gcm"
  DELIVERY_TOKEN_SALT = "mitsubachi email authentication delivery token"

  LOGIN_CODE_SALT = "mitsubachi email authentication login code"
  LOGIN_CODE_DIGITS = 8
  LOGIN_CODE_MAX_ATTEMPTS = 5

  # 登録の入口。個別の招待か、セルフサービス型招待リンクのどちらか（ログインではどちらも無い）。
  belongs_to :organization_invite, optional: true
  belongs_to :organization_signup_link, optional: true
  # Discord アカウントの連携を申請した利用者。登録とログインでは nil。
  belongs_to :user, optional: true

  validates :email, :token, :expires_at, :purpose, presence: true
  validates :token, uniqueness: true
  validates :purpose, inclusion: { in: PURPOSES }

  # メールのリンクに入れる値から確認コードを求める。別に保存したりメールのジョブに渡したりすると、
  # キューの DB やログに平文が残る。
  def self.login_code_for(raw_token)
    key = Rails.application.key_generator.generate_key(LOGIN_CODE_SALT, 32)
    (OpenSSL::HMAC.hexdigest("SHA256", key, "code:#{raw_token}").to_i(16) % 10**LOGIN_CODE_DIGITS).to_s.rjust(LOGIN_CODE_DIGITS, "0")
  end

  # 確認コードは桁数が少なく、DB が漏れると総当たりで元の値が分かる。アプリの鍵を混ぜて、DB だけでは照合できないようにする。
  # binding は申し込んだブラウザのセッションにだけ入る値で、ほかのブラウザからはコードを試せない。
  def self.code_digest(code, binding)
    key = Rails.application.key_generator.generate_key(LOGIN_CODE_SALT, 32)
    OpenSSL::HMAC.hexdigest("SHA256", key, "#{binding}:#{code}")
  end

  def registration?
    purpose == "registration"
  end

  def login?
    purpose == "login"
  end

  def discord_link?
    purpose == "discord_link"
  end

  def delivery_token=(raw_token)
    self.delivery_token_ciphertext =
      if raw_token.present?
        self.class.delivery_token_encryptor.encrypt_and_sign(raw_token)
      end
  end

  def delivery_token
    return if delivery_token_ciphertext.blank?

    self.class.delivery_token_encryptor.decrypt_and_verify(delivery_token_ciphertext)
  end

  # 公開の招待リンクから送るログイン用のメールには、申し込んだブラウザと結び付ける値が無いので付けない。
  def login_code
    self.class.login_code_for(delivery_token) if code_digest && delivery_token
  end

  def self.delivery_token_encryptor
    key = Rails.application.key_generator.generate_key(DELIVERY_TOKEN_SALT, 32)

    ActiveSupport::MessageEncryptor.new(key, cipher: DELIVERY_TOKEN_CIPHER)
  end
end
