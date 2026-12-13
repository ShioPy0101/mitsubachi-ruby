require "test_helper"

class MagicLinksConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  test "同じ招待を同時に確定しても所属の作成と消費は一度だけ" do
    organization = Organization.create!(name: "invitation-race-#{SecureRandom.hex(8)}")
    invite = organization.organization_invites.create!(code: SecureRandom.urlsafe_base64(18), expires_at: 1.day.from_now)
    registration = Auth::MagicLinks.new.request_registration(
      email: "invite-race-#{SecureRandom.hex(8)}@example.test", invite_code: invite.code
    )
    ready = Queue.new
    start = Queue.new
    attempts = 2.times.map do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          start.pop
          Auth::MagicLinks.new.verify(registration.token, expected_purpose: "registration")
          :registered
        rescue Auth::MagicLinks::Failure
          :rejected
        end
      end
    end
    2.times { ready.pop }
    2.times { start << true }

    assert_equal %i[registered rejected], attempts.map(&:value).sort
    assert_equal registration.user, invite.reload.used_by_user
    assert invite.used_at
    assert_equal 1, registration.user.organization_memberships.where(organization: organization).count
  ensure
    invite&.email_authentications&.delete_all
    invite&.destroy!
    registration&.user&.destroy!
    organization&.reload&.destroy!
  end
end
