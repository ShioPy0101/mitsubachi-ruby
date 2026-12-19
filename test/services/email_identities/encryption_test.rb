require "test_helper"

class EmailIdentities::EncryptionTest < ActiveSupport::TestCase
  test "encrypts the normalized address with a fresh nonce each time" do
    first = EmailIdentities::Encryption.encrypt("  Test@Example.COM ")
    second = EmailIdentities::Encryption.encrypt("test@example.com")

    refute_equal first, second
    refute_includes first, "example.com"
    assert_equal "test@example.com", EmailIdentities::Encryption.decrypt(first)
    assert_equal "test@example.com", EmailIdentities::Encryption.decrypt(second)
  end

  test "uses a key independent from the HMAC key and secret key base" do
    ciphertext = EmailIdentities::Encryption.encrypt("test@example.com")

    with_env("EMAIL_ENCRYPTION_KEY" => ENV["EMAIL_IDENTITY_HMAC_KEY"]) do
      assert_raises(EmailIdentities::Encryption::DecryptionError) { EmailIdentities::Encryption.decrypt(ciphertext) }
    end
  end

  test "rejects tampered ciphertext" do
    ciphertext = EmailIdentities::Encryption.encrypt("test@example.com")
    tampered = ciphertext.sub(/"p":"(.)/) { %("p":"#{$1 == "A" ? "B" : "A"}) }

    refute_equal ciphertext, tampered
    assert_raises(EmailIdentities::Encryption::DecryptionError) { EmailIdentities::Encryption.decrypt(tampered) }
  end

  test "decrypts with previous keys during rotation and encrypts with the current key" do
    old_key = "old-email-encryption-key-for-tests-only"
    new_key = "new-email-encryption-key-for-tests-only"
    old_ciphertext = with_env("EMAIL_ENCRYPTION_KEY" => old_key) { EmailIdentities::Encryption.encrypt("test@example.com") }

    with_env("EMAIL_ENCRYPTION_KEY" => new_key, "EMAIL_ENCRYPTION_PREVIOUS_KEYS" => old_key) do
      assert_equal "test@example.com", EmailIdentities::Encryption.decrypt(old_ciphertext)
      refute EmailIdentities::Encryption.current_key?(old_ciphertext)
      assert EmailIdentities::Encryption.current_key?(EmailIdentities::Encryption.encrypt("test@example.com"))
    end

    with_env("EMAIL_ENCRYPTION_KEY" => new_key) do
      assert_raises(EmailIdentities::Encryption::DecryptionError) { EmailIdentities::Encryption.decrypt(old_ciphertext) }
    end
  end

  test "refuses a missing or short key without fallback" do
    [ nil, "short" ].each do |value|
      with_env("EMAIL_ENCRYPTION_KEY" => value) do
        assert_raises(EmailIdentities::Encryption::ConfigurationError) { EmailIdentities::Encryption.encrypt("test@example.com") }
      end
    end
  end

  test "returns nil for display when decryption is unavailable" do
    ciphertext = EmailIdentities::Encryption.encrypt("test@example.com")

    with_env("EMAIL_ENCRYPTION_KEY" => nil) do
      assert_nil EmailIdentities::Encryption.decrypt_or_nil(ciphertext)
    end
    assert_nil EmailIdentities::Encryption.decrypt_or_nil(nil)
  end
end
