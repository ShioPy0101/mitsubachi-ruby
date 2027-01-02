require "openssl"
require "json"

module PushNotifications
  # 配信元（Google・Mozilla・Apple・Microsoft）に、送り主がこのサービスであることを示す署名（RFC 8292）。
  # 公開鍵は端末の購読にも入るので、鍵を替えると、すべての端末で通知を有効にし直す必要がある。
  class Vapid
    EXPIRES_IN = 12 * 60 * 60

    class << self
      # 3つの環境変数がそろうまで、通知の機能を出さない。
      def configured?
        %w[VAPID_PUBLIC_KEY VAPID_PRIVATE_KEY VAPID_SUBJECT].all? { |name| ENV[name].to_s != "" }
      end

      def public_key
        ENV["VAPID_PUBLIC_KEY"] if configured?
      end

      def from_env
        new(public_key: ENV.fetch("VAPID_PUBLIC_KEY"), private_key: ENV.fetch("VAPID_PRIVATE_KEY"), subject: ENV.fetch("VAPID_SUBJECT"))
      end

      def encode(bytes) = [ bytes ].pack("m0").tr("+/", "-_").delete("=")

      def decode(text) = text.to_s.tr("-_", "+/").unpack1("m")

      # @return [Hash] 環境変数に設定する新しい鍵の組
      def generate
        key = OpenSSL::PKey::EC.generate("prime256v1")
        { public_key: encode(key.public_key.to_octet_string(:uncompressed)), private_key: encode(key.private_key.to_s(2).rjust(32, "\0")) }
      end
    end

    # @param public_key [String] 非圧縮の公開鍵（65バイト）の base64url
    # @param private_key [String] 秘密鍵（32バイト）の base64url
    # @param subject [String] 配信元からの連絡先。mailto: か https: の URL
    def initialize(public_key:, private_key:, subject:)
      @public_key = public_key
      @private_key = private_key
      @subject = subject
    end

    # @param audience [String] 送信先の origin
    def authorization(audience, now: Time.now)
      claims = { aud: audience, exp: now.to_i + EXPIRES_IN, sub: @subject }
      input = [ { typ: "JWT", alg: "ES256" }, claims ].map { |part| self.class.encode(JSON.generate(part)) }.join(".")
      "vapid t=#{input}.#{self.class.encode(sign(input))}, k=#{@public_key}"
    end

    private

    # OpenSSL は DER で返すが、JWS（RFC 7518）は r と s を32バイトずつ並べる。
    def sign(input)
      OpenSSL::ASN1.decode(key.sign("SHA256", input)).value.map { |part| part.value.to_s(2).rjust(32, "\0") }.join
    end

    # OpenSSL 3 では、作った鍵に後から値を入れられない。SEC 1 の DER を組み立てて読み込む。
    def key
      OpenSSL::PKey::EC.new(OpenSSL::ASN1::Sequence([
        OpenSSL::ASN1::Integer(1),
        OpenSSL::ASN1::OctetString(self.class.decode(@private_key)),
        OpenSSL::ASN1::ObjectId("prime256v1", 0, :EXPLICIT),
        OpenSSL::ASN1::BitString(self.class.decode(@public_key), 1, :EXPLICIT)
      ]).to_der)
    end
  end
end
