require "test_helper"
require "test_helpers/lock_race_helper"

class MagicLinksConcurrencyTest < ActiveSupport::TestCase
  include LockRaceHelper

  self.use_transactional_tests = false

  test "同じ招待を同時に確定しても所属の作成と消費は一度だけ" do
    organization = organizations(:one)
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
    registration&.authentication&.destroy!
    invite&.reload&.destroy!
    registration&.user&.destroy!
  end

  # 前のメールのリンクの確認と、メールアドレスの入力し直しが重なる場合。どちらが先でも、招待の利用は一度だけ。
  test "確認と入力し直しが重なっても、先に進んだ方だけが有効になる" do
    %i[verify retry].each do |first|
      organization = organizations(:one)
      invite = organization.organization_invites.create!(code: SecureRandom.urlsafe_base64(18), expires_at: 1.day.from_now)
      emails = Array.new(2) { "retry-race-#{SecureRandom.hex(8)}@example.test" }
      token = Auth::MagicLinks.new.request_registration(email: emails.first, invite_code: invite.code).token
      tasks = {
        verify: -> { Auth::MagicLinks.new.verify(token, expected_purpose: "registration") },
        retry: -> { Auth::MagicLinks.new.request_registration(email: emails.second, invite_code: invite.code) }
      }
      order = [ first, (tasks.keys - [ first ]).first ]
      won, lost = race_behind(-> { OrganizationInvite.lock.find(invite.id) }, *tasks.values_at(*order))

      assert_not_kind_of Exception, won
      assert_kind_of Auth::MagicLinks::Failure, lost
      joined = organization.organization_memberships.joins(:user).where(users: { email: emails })
      assert_equal(first == :verify ? 1 : 0, joined.count)
      assert_equal first == :verify, invite.reload.used_at.present?
    ensure
      EmailAuthentication.where(organization_invite: invite).delete_all
      invite&.delete
      users = User.where(email: emails)
      OrganizationMembership.where(user: users).delete_all
      users.delete_all
    end
  end
end
