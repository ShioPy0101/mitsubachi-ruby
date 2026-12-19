require "test_helper"

class EmailIdentityKeyTest < ActiveSupport::TestCase
  test "verifies both configured keys against stored check data" do
    assert EmailIdentityKey.verify_all!
    assert_equal({ hmac: "ok", encryption: "ok" }, EmailIdentityKey.status)
  end

  test "detects a changed or missing HMAC key without touching check data" do
    stored = EmailIdentityKey.find(1).attributes

    with_env("EMAIL_IDENTITY_HMAC_KEY" => "another-hmac-key-of-at-least-32-bytes!!") do
      assert_raises(EmailIdentities::Digest::ConfigurationError) { EmailIdentityKey.verify! }
      assert_raises(EmailIdentities::Digest::ConfigurationError) { EmailIdentityKey.setup! }
      assert_equal "invalid", EmailIdentityKey.status[:hmac]
    end
    with_env("EMAIL_IDENTITY_HMAC_KEY" => nil) do
      assert_raises(EmailIdentities::Digest::ConfigurationError) { EmailIdentityKey.verify! }
    end
    assert_equal stored, EmailIdentityKey.find(1).attributes
  end

  test "detects a changed or missing encryption key without overwriting check data" do
    stored = EmailIdentityKey.find(1).attributes

    with_env("EMAIL_ENCRYPTION_KEY" => "another-encryption-key-of-32-bytes!!!!") do
      EmailIdentityKey.verify!
      assert_raises(EmailIdentities::Encryption::ConfigurationError) { EmailIdentityKey.verify_encryption! }
      assert_raises(EmailIdentities::Encryption::ConfigurationError) { EmailIdentityKey.setup! }
      assert_equal({ hmac: "ok", encryption: "invalid" }, EmailIdentityKey.status)
    end
    with_env("EMAIL_ENCRYPTION_KEY" => nil) do
      assert_raises(EmailIdentities::Encryption::ConfigurationError) { EmailIdentityKey.verify_all! }
    end
    assert_equal stored, EmailIdentityKey.find(1).attributes
  end

  test "reports missing check data instead of generating it implicitly" do
    EmailIdentityKey.delete_all

    assert_equal({ hmac: "invalid", encryption: "invalid" }, EmailIdentityKey.status)
    assert_raises(EmailIdentities::Digest::ConfigurationError) { EmailIdentityKey.verify! }
    assert_equal 0, EmailIdentityKey.count
  end

  test "explicit setup creates check data once and adds encryption check to an HMAC-only row" do
    EmailIdentityKey.delete_all
    EmailIdentityKey.setup!
    first = EmailIdentityKey.find(1).attributes
    EmailIdentityKey.setup!
    assert_equal first, EmailIdentityKey.find(1).attributes

    EmailIdentityKey.update_all(encryption_check: nil)
    EmailIdentityKey.setup!
    assert EmailIdentityKey.verify_all!
  end
end
