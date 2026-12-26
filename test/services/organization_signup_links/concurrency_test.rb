require "test_helper"
require "test_helpers/lock_race_helper"

module OrganizationSignupLinks
  class ConcurrencyTest < ActiveSupport::TestCase
    include LockRaceHelper

    self.use_transactional_tests = false

    setup do
      @suffix = SecureRandom.hex(4)
      @link = OrganizationSignupLink.create!(admin_name: "race-#{@suffix}", ai_usage_policy: ai_usage_policies(:browser), remaining_uses: 1,
        created_by_user: users(:two))
    end

    teardown do
      reservations = OrganizationReservation.where(organization_signup_link: @link)
      organization_ids = reservations.pluck(:organization_id)
      EmailAuthentication.where(organization_signup_link: @link).delete_all
      reservations.delete_all
      OrganizationMembership.where(organization_id: organization_ids).delete_all
      User.where("email LIKE ?", "%-#{@suffix}@example.com").delete_all
      Organization.where(id: organization_ids).delete_all
      @link.delete
    end

    test "残り1回に2人の確認が重なっても、テナントは1つだけ作り、断った人のメールは使用済みにしない" do
      tokens = %w[a b].map { |name| token_for(name) }
      won, lost = race(*tokens.map { |token| verify(token) })
      assert_kind_of Auth::MagicLinks::VerificationResult, won
      assert_equal :invitation_exhausted, lost.code
      assert_counts remaining: 0, used: 1
      assert_nil User.find_by(email: email("b"))

      @link.reload.change_remaining_uses!(1, expected_lock_version: @link.lock_version)
      assert verify(tokens.last).call.reservation.organization
      assert_counts remaining: 0, used: 2
    end

    test "同じメールのリンクを同時に開いても、テナントと回数の消費は1つだけ" do
      @link.update!(remaining_uses: 5)
      token = token_for("same")
      won, lost = race(verify(token), verify(token))
      assert_kind_of Auth::MagicLinks::VerificationResult, won
      assert_kind_of Auth::MagicLinks::Failure, lost
      assert_counts remaining: 4, used: 1
    end

    test "登録が先なら、消費を見ていない残り回数の変更は断る" do
      @link.update!(remaining_uses: 5)
      version = @link.lock_version
      signup, change = race(verify(token_for("first")), change_to(6, version))
      assert_kind_of Auth::MagicLinks::VerificationResult, signup
      assert_kind_of ActiveRecord::StaleObjectError, change
      assert_counts remaining: 4, used: 1
    end

    test "残り回数の変更が先なら、変更後の値から1回だけ減らす" do
      change, signup = race(change_to(10, @link.lock_version), verify(token_for("second")))
      assert_not_kind_of Exception, change
      assert_kind_of Auth::MagicLinks::VerificationResult, signup
      assert_counts remaining: 9, used: 1
    end

    test "無効化が先なら登録を断り、登録が先ならそのテナントを残して無効化する" do
      revoke = -> { OrganizationSignupLink.find(@link.id).revoke! }
      revoked, signup = race(revoke, verify(token_for("late")))
      assert_not_kind_of Exception, revoked
      assert_equal :invitation_revoked, signup.code
      assert_counts remaining: 1, used: 0

      @link.reload.update!(revoked_at: nil)
      signup, revoked = race(verify(token_for("early")), revoke)
      assert_kind_of Auth::MagicLinks::VerificationResult, signup
      assert_not_kind_of Exception, revoked
      assert_equal "revoked", @link.reload.status
      assert_counts remaining: 0, used: 1
    end

    private

    # リンクの行をほかの接続が持っている間に、2つの処理を渡した順に並ばせる。
    def race(*tasks)
      race_behind(-> { OrganizationSignupLink.lock.find(@link.id) }, *tasks)
    end

    def email(name)
      "#{name}-#{@suffix}@example.com"
    end

    def token_for(name)
      Auth::MagicLinks.new.request_registration(email: email(name), invite_code: @link.code, display_name: name).token
    end

    def verify(token)
      -> { Auth::MagicLinks.new.verify(token, expected_purpose: "registration") }
    end

    def change_to(value, version)
      -> { OrganizationSignupLink.find(@link.id).change_remaining_uses!(value, expected_lock_version: version) }
    end

    # 累計は、実際に作ったテナントの数とも一致する。
    def assert_counts(remaining:, used:)
      @link.reload
      assert_equal [ remaining, used, used ], [ @link.remaining_uses, @link.used_count, @link.organization_reservations.where.not(completed_at: nil).count ]
    end
  end
end
