require "test_helper"

class UserTest < ActiveSupport::TestCase
  test "email uniqueness validation is case insensitive" do
    User.create!(
      organization: organizations(:one),
      email: "Test@example.com",
      password: "password123"
    )

    duplicate = User.new(
      organization: organizations(:one),
      email: "test@example.com",
      password: "password123"
    )

    assert_not duplicate.valid?
    assert_includes duplicate.errors[:email], "has already been taken"
  end

  test "email is stripped before save" do
    user = User.create!(
      organization: organizations(:one),
      email: "  spaced@example.com  ",
      password: "password123"
    )

    assert_equal "spaced@example.com", user.email
  end

  test "email is downcased before save" do
    user = User.create!(
      organization: organizations(:one),
      email: "LOWERCASE@example.com",
      password: "password123"
    )

    assert_equal "lowercase@example.com", user.email
  end

  test "database unique index rejects case-insensitive duplicates" do
    now = Time.current
    organization = organizations(:one)

    User.insert_all!([
      {
        organization_id: organization.id,
        email_digest: EmailIdentities::Digest.call("DbCase@example.com"),
        encrypted_password: "password",
        created_at: now,
        updated_at: now
      }
    ])

    assert_raises ActiveRecord::RecordNotUnique do
      User.insert_all!([
        {
          organization_id: organization.id,
          email_digest: EmailIdentities::Digest.call("dbcase@example.com"),
          encrypted_password: "password",
          created_at: now,
          updated_at: now
        }
      ])
    end
  end

  test "email exists only in request memory and Devise lookup uses digest" do
    user = User.create!(organization: organizations(:one), email: " Private@Example.com ", password: "password123")
    assert_equal EmailIdentities::Digest.call("private@example.com"), user.email_digest
    assert_nil User.connection.select_value("SELECT email FROM users WHERE id = #{user.id}")
    assert_nil user.reload.email
    found = User.find_for_database_authentication(email: " PRIVATE@example.com ")
    assert_equal user.id, found.id
    assert_equal "private@example.com", found.email
    assert_equal user.id, User.find(user.id).tap { |record| record.update!(display_name: "Private") }.id
  end

  test "stores the address encrypted for recovery without plaintext" do
    user = User.create!(organization: organizations(:one), email: " Cipher@Example.com ", password: "password123")
    stored = User.connection.select_value("SELECT email_ciphertext FROM users WHERE id = #{user.id}")

    refute_includes stored, "cipher@example.com"
    assert_equal "cipher@example.com", EmailIdentities::Encryption.decrypt(stored)
    assert_equal "cipher@example.com", user.reload.decrypted_email
  end

  test "rejects identity writes when the encryption key does not match" do
    with_env("EMAIL_ENCRYPTION_KEY" => "a-different-email-encryption-key-123456") do
      assert_raises(EmailIdentities::Encryption::ConfigurationError) do
        User.create!(organization: organizations(:one), email: "wrongkey@example.com", password: "password123")
      end
    end
    assert_not User.exists?(email_digest: EmailIdentities::Digest.call("wrongkey@example.com"))
  end

  test "login lookup continues while the encryption key is unavailable" do
    with_env("EMAIL_ENCRYPTION_KEY" => nil) do
      assert_equal users(:one).id, User.with_email("TEST1@example.com").first.id
      found = User.find_for_database_authentication(email: "TEST1@example.com")
      assert_equal "test1@example.com", found.email
      assert_not found.changed?
      assert_nil users(:one).decrypted_email
    end
  end

  test "display_name is normalized and unique within organization" do
    user = users(:one)
    user.update!(display_name: "  表示名テスト  ")

    assert_equal "表示名テスト", user.display_name

    duplicate = User.new(
      organization: user.organization,
      email: "duplicate@example.com",
      password: "password123",
      display_name: "表示名テスト"
    )

    assert_not duplicate.valid?
    assert_includes duplicate.errors[:display_name], "has already been taken"
  end

  test "display_name rejects control characters" do
    user = users(:one)
    user.display_name = "bad\nname"

    assert_not user.valid?
    assert_includes user.errors[:display_name], "に制御文字は使用できません"
  end
end
