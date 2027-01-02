require "test_helper"

class PushNotifications::MessageEncryptionTest < ActiveSupport::TestCase
  Vapid = PushNotifications::Vapid
  Encryption = PushNotifications::MessageEncryption

  # https://www.rfc-editor.org/rfc/rfc8291#appendix-A
  RECEIVER_PUBLIC = "BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4"
  AUTH = "BTBZMqHH6r4Tts7J_aSIgg"
  SENDER_PUBLIC = "BP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A8"
  SENDER_PRIVATE = "yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw"
  SALT = "DGv6ra1nlYgDCS1FRnbzlw"
  EXPECTED = "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN"

  test "RFC 8291 の例と同じ本文になる" do
    sender = Vapid.new(public_key: SENDER_PUBLIC, private_key: SENDER_PRIVATE, subject: "").send(:key)
    body = Encryption.encrypt("When I grow up, I want to be a watermelon",
      p256dh: Vapid.decode(RECEIVER_PUBLIC), auth: Vapid.decode(AUTH), sender: sender, salt: Vapid.decode(SALT))

    assert_equal EXPECTED, Vapid.encode(body)
  end

  test "端末の鍵として使えない値を断る" do
    [ "", "x" * 65, "\x04".b + "\xff".b * 64 ].each do |key|
      assert_raises(Encryption::InvalidKey) { Encryption.encrypt("a", p256dh: key, auth: "a" * 16) }
    end
    assert_raises(Encryption::InvalidKey) { Encryption.encrypt("a", p256dh: Vapid.decode(RECEIVER_PUBLIC), auth: "short") }
  end

  test "VAPID の署名は、作った公開鍵で確かめられる" do
    pair = Vapid.generate
    header = Vapid.new(**pair, subject: "mailto:admin@example.com").authorization("https://push.example", now: Time.at(1_800_000_000))
    token, key = header.match(/\Avapid t=(\S+), k=(\S+)\z/).captures
    assert_equal pair[:public_key], key

    header, claims, signature = token.split(".")
    assert_equal({ "typ" => "JWT", "alg" => "ES256" }, JSON.parse(Vapid.decode(header)))
    assert_equal({ "aud" => "https://push.example", "exp" => 1_800_043_200, "sub" => "mailto:admin@example.com" }, JSON.parse(Vapid.decode(claims)))
    r, s = Vapid.decode(signature).unpack("a32a32").map { |part| OpenSSL::ASN1::Integer(OpenSSL::BN.new(part, 2)) }
    der = OpenSSL::ASN1::Sequence([ r, s ]).to_der
    assert Vapid.new(**pair, subject: "").send(:key).verify("SHA256", der, "#{header}.#{claims}")
  end
end
