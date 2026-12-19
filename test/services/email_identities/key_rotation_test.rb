require "test_helper"

class EmailIdentities::KeyRotationTest < ActiveSupport::TestCase
  OLD_ENCRYPTION_KEY = ENV.fetch("EMAIL_ENCRYPTION_KEY")
  NEW_ENCRYPTION_KEY = "rotated-email-encryption-key-for-tests-only"
  NEW_HMAC_KEY = "rotated-email-hmac-key-for-tests-only-123"

  setup do
    @invite = OrganizationInvite.create!(organization: organizations(:one), code: "rotation-invite",
                                         expires_at: 1.day.from_now, email: "invitee@example.com")
  end

  test "re-encrypts every address with the new key after verifying its digest" do
    with_env("EMAIL_ENCRYPTION_KEY" => NEW_ENCRYPTION_KEY, "EMAIL_ENCRYPTION_PREVIOUS_KEYS" => OLD_ENCRYPTION_KEY) do
      assert_equal User.count + 1, EmailIdentities::KeyRotation.new.reencrypt!
      assert_equal 0, EmailIdentities::KeyRotation.new.reencrypt!
    end

    with_env("EMAIL_ENCRYPTION_KEY" => NEW_ENCRYPTION_KEY) do
      assert EmailIdentityKey.verify_all!
      assert_equal "test1@example.com", users(:one).reload.decrypted_email
      assert_equal "invitee@example.com", @invite.reload.decrypted_email
    end
    with_env("EMAIL_ENCRYPTION_KEY" => OLD_ENCRYPTION_KEY) do
      assert_raises(EmailIdentities::Encryption::ConfigurationError) { EmailIdentityKey.verify_encryption! }
    end
  end

  test "re-encryption without the previous key changes nothing" do
    before = users(:one).email_ciphertext
    with_env("EMAIL_ENCRYPTION_KEY" => NEW_ENCRYPTION_KEY) do
      assert_raises(EmailIdentities::Encryption::ConfigurationError) { EmailIdentities::KeyRotation.new.reencrypt! }
    end
    assert_equal before, users(:one).reload.email_ciphertext
  end

  test "re-encryption stops on a ciphertext that does not match its digest" do
    users(:two).update_column(:email_ciphertext, EmailIdentities::Encryption.encrypt("someone-else@example.com"))
    before = users(:one).reload.email_ciphertext

    with_env("EMAIL_ENCRYPTION_KEY" => NEW_ENCRYPTION_KEY, "EMAIL_ENCRYPTION_PREVIOUS_KEYS" => OLD_ENCRYPTION_KEY) do
      assert_raises(RuntimeError) { EmailIdentities::KeyRotation.new.reencrypt! }
    end
    assert_equal before, users(:one).reload.email_ciphertext
  end

  test "rebuilds HMAC digests from ciphertext without the lost key" do
    raw_token = "rotation-login-token"
    EmailAuthentication.create!(email: "test1@example.com", token: Digest::SHA256.hexdigest(raw_token),
                                expires_at: 10.minutes.from_now, purpose: "login")

    with_env("EMAIL_IDENTITY_HMAC_KEY" => nil) do
      assert_equal User.count + 1, EmailIdentities::KeyRotation.new.rebuild_digests!(new_key: NEW_HMAC_KEY)
    end

    with_env("EMAIL_IDENTITY_HMAC_KEY" => NEW_HMAC_KEY) do
      assert EmailIdentityKey.verify_all!
      assert_equal users(:one).id, User.with_email("TEST1@example.com").first.id
      assert_equal EmailIdentities::Digest.call("invitee@example.com"), @invite.reload.email_digest
      error = assert_raises(Auth::MagicLinks::Failure) { Auth::MagicLinks.new.verify(raw_token) }
      assert_equal :unauthorized, error.status
    end
    assert_raises(EmailIdentities::Digest::ConfigurationError) { EmailIdentityKey.verify! }
  end

  test "digest rebuild requires a valid new key and the encryption key" do
    before = users(:one).email_digest
    assert_raises(EmailIdentities::Digest::ConfigurationError) { EmailIdentities::KeyRotation.new.rebuild_digests!(new_key: "short") }
    with_env("EMAIL_ENCRYPTION_KEY" => NEW_ENCRYPTION_KEY) do
      assert_raises(EmailIdentities::Encryption::ConfigurationError) { EmailIdentities::KeyRotation.new.rebuild_digests!(new_key: NEW_HMAC_KEY) }
    end
    users(:two).update_column(:email_ciphertext, "broken")
    assert_raises(RuntimeError) { EmailIdentities::KeyRotation.new.rebuild_digests!(new_key: NEW_HMAC_KEY) }
    assert_equal before, users(:one).reload.email_digest
    assert EmailIdentityKey.verify!
  end
end
