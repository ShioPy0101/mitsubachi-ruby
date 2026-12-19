require "test_helper"

class OrganizationInviteTest < ActiveSupport::TestCase
  test "code and expires_at are required" do
    invite = OrganizationInvite.new(organization: organizations(:one))

    assert_not invite.valid?
    assert_includes invite.errors[:code], "can't be blank"
    assert_includes invite.errors[:expires_at], "can't be blank"
  end

  test "restricted invitation email is stored as digest and ciphertext" do
    invite = OrganizationInvite.create!(organization: organizations(:one), code: "cipher-invite", expires_at: 1.day.from_now,
                                        email: " Invitee@Example.com ")

    assert_equal EmailIdentities::Digest.call("invitee@example.com"), invite.email_digest
    refute_includes invite.email_ciphertext, "invitee@example.com"
    assert_equal "invitee@example.com", invite.reload.decrypted_email
  end
end
