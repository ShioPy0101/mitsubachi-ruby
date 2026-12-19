require "openssl"

module EmailIdentities
  # 復旧・鍵ローテーション用にメールアドレスを AES-256-GCM で保存する。
  # 暗号処理は Rails 標準の ActiveRecord::Encryption（毎回ランダムな96bit IV）に任せ、
  # HMAC 鍵・secret_key_base とは独立した専用鍵だけを使う。
  class Encryption
    class ConfigurationError < StandardError; end
    class DecryptionError < StandardError; end

    MINIMUM_KEY_BYTES = 32
    # 鍵導出の salt はコード内の固定値で、復号に必要な設定を鍵以外に増やさない。
    # 変更すると既存暗号文を復号できないため、変更時は名前の版を上げて移行する。
    KEY_DERIVATION_SALT = "mitsubachi/email-encryption/aes-256-gcm/v1".freeze

    class << self
      def encrypt(email)
        encryptor.encrypt(Digest.normalize(email), key_provider: key_provider)
      end

      # 現在の鍵と、ローテーション中だけ設定する旧鍵で復号する。
      def decrypt(ciphertext)
        encryptor.decrypt(ciphertext.to_s, key_provider: key_provider)
      rescue ActiveRecord::Encryption::Errors::Base
        raise DecryptionError, "Email ciphertext could not be decrypted"
      end

      # 表示用。鍵の異常時もログインなどHMACだけの機能は継続させ、復号結果だけ返さない。
      def decrypt_or_nil(ciphertext)
        return if ciphertext.blank?

        decrypt(ciphertext)
      rescue ConfigurationError, DecryptionError => error
        Rails.logger.warn("[email_identities] email decryption unavailable error=#{error.class}")
        nil
      end

      # 現在の鍵で暗号化されたものか。旧鍵だけで復号できる暗号文の再暗号化判定に使う。
      def current_key?(ciphertext)
        encryptor.decrypt(ciphertext.to_s, key_provider: current_key_provider)
        true
      rescue ActiveRecord::Encryption::Errors::Base
        false
      end

      def key_provider
        ActiveRecord::Encryption::KeyProvider.new(previous_keys + [ current_key ])
      end

      private

      def current_key_provider
        ActiveRecord::Encryption::KeyProvider.new([ current_key ])
      end

      def current_key
        derive(ENV["EMAIL_ENCRYPTION_KEY"].presence || Rails.application.credentials[:email_encryption_key])
      end

      def previous_keys
        ENV["EMAIL_ENCRYPTION_PREVIOUS_KEYS"].to_s.split(",").map(&:strip).reject(&:blank?).map { |value| derive(value) }
      end

      def derive(value)
        unless value.is_a?(String) && value.bytesize >= MINIMUM_KEY_BYTES
          raise ConfigurationError, "Configure a dedicated email_encryption_key of at least #{MINIMUM_KEY_BYTES} bytes"
        end

        secret = OpenSSL::KDF.hkdf(value, salt: KEY_DERIVATION_SALT, info: "email", length: 32, hash: "SHA256")
        ActiveRecord::Encryption::Key.new(secret)
      end

      def encryptor
        ActiveRecord::Encryption::Encryptor.new(compress: false)
      end
    end
  end
end
