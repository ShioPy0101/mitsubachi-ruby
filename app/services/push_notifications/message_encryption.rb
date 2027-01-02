require "openssl"
require "securerandom"

module PushNotifications
  # 通知の本文を、受け取る端末だけが読めるように暗号化する（RFC 8291、aes128gcm）。配信元は中身を読めない。
  #
  # 手順が短く標準ライブラリだけで書けるので、gem は追加していない。RFC の例と一致することをテストで確かめている。
  module MessageEncryption
    RECORD_SIZE = 4096
    # 1つのレコードに収める。収まらない通知は作らない。
    MAX_PAYLOAD_BYTES = 3_000
    PUBLIC_KEY_BYTES = 65
    AUTH_BYTES = 16

    class InvalidKey < StandardError; end

    module_function

    # @param p256dh [String] 端末の公開鍵（バイト列）
    # @param auth [String] 端末と共有する値（バイト列）
    # @param sender [OpenSSL::PKey::EC] 1通ごとに作る鍵。テスト以外では渡さない
    # @return [String] 要求の本文
    def encrypt(payload, p256dh:, auth:, sender: OpenSSL::PKey::EC.generate("prime256v1"), salt: SecureRandom.bytes(16))
      raise ArgumentError, "payload is too large" if payload.bytesize > MAX_PAYLOAD_BYTES

      receiver = public_point(p256dh)
      raise InvalidKey, "auth" unless auth.bytesize == AUTH_BYTES

      sender_public = sender.public_key.to_octet_string(:uncompressed)
      secret = hkdf(sender.dh_compute_key(receiver), salt: auth, info: "WebPush: info\0".b + p256dh.b + sender_public, length: 32)
      cipher = OpenSSL::Cipher.new("aes-128-gcm").encrypt
      cipher.key = hkdf(secret, salt: salt, info: "Content-Encoding: aes128gcm\0", length: 16)
      cipher.iv = hkdf(secret, salt: salt, info: "Content-Encoding: nonce\0", length: 12)
      # 最後のレコードを表す区切り。
      body = cipher.update(payload.b + "\x02".b) + cipher.final + cipher.auth_tag
      [ salt, [ RECORD_SIZE ].pack("N"), [ sender_public.bytesize ].pack("C"), sender_public, body ].map(&:b).join
    end

    # 端末から届いた値が曲線上の点でなければ断る。
    def public_point(bytes)
      raise InvalidKey, "p256dh" unless bytes.bytesize == PUBLIC_KEY_BYTES && bytes.getbyte(0) == 4

      OpenSSL::PKey::EC::Point.new(OpenSSL::PKey::EC::Group.new("prime256v1"), OpenSSL::BN.new(bytes, 2))
    rescue OpenSSL::PKey::EC::Point::Error
      raise InvalidKey, "p256dh"
    end

    def hkdf(key, salt:, info:, length:)
      OpenSSL::KDF.hkdf(key, salt: salt, info: info, length: length, hash: "SHA256")
    end
  end
end
