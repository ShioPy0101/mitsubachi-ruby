require "test_helper"

module OrganizationSignupLinks
  # メール認証や招待コードを使わずに、認証を終えた利用者だけを渡して確かめる。
  class ProvisioningTest < ActiveSupport::TestCase
    setup do
      @link = OrganizationSignupLink.create!(admin_name: "公開", ai_usage_policy: ai_usage_policies(:gemini), audio_only_uploads: true,
        remaining_uses: 1, created_by_user: users(:two))
    end

    test "ポリシーと音声限定を適用したテナントを作り、組織管理者にして回数を1つ使う" do
      reservation = Provisioning.call(link: @link, registration_method: "email") { create_user("丸山") }
      organization = reservation.organization
      assert_equal [ "丸山の組織", ai_usage_policies(:gemini), true ], [ organization.name, organization.ai_usage_policy, organization.audio_only_uploads ]
      assert reservation.registrant_user.active_membership_for(organization).organization_admin?
      assert_equal organization, reservation.registrant_user.organization
      assert_equal [ 0, 1, "completed" ], [ @link.reload.remaining_uses, @link.used_count, reservation.status ]
    end

    test "受け付けられないリンクでは、利用者も作らない" do
      { exhausted: { remaining_uses: 0 }, expired: { expires_at: 1.minute.ago }, revoked: { revoked_at: Time.current } }.each do |reason, attributes|
        link = OrganizationSignupLink.create!(admin_name: "公開", ai_usage_policy: ai_usage_policies(:browser), created_by_user: users(:two), **attributes)
        error = assert_no_difference [ "User.count", "Organization.count" ] do
          assert_raises(OrganizationSignupLink::Unavailable) { Provisioning.call(link: link, registration_method: "email") { flunk "利用者を作ろうとしました" } }
        end
        assert_equal reason, error.reason
        assert_equal 0, link.reload.used_count
      end
    end

    test "許可していない認証方式では、利用者もテナントも作らない" do
      @link.update!(registration_method: "x_twitter")
      assert_no_difference [ "User.count", "Organization.count" ] do
        error = assert_raises(OrganizationSignupLink::Unavailable) { Provisioning.call(link: @link, registration_method: "email") { flunk "利用者を作ろうとしました" } }
        assert_equal :method_not_allowed, error.reason
      end
      assert Provisioning.call(link: @link, registration_method: "x_twitter") { create_user("X") }.organization
    end

    test "登録を終えた利用者と停止中の利用者は断り、回数を使わない" do
      suspended = create_user("停止")
      suspended.update!(suspended_at: Time.current)
      [ users(:one), users(:two), suspended ].each do |user|
        assert_no_difference -> { Organization.count } do
          assert_raises(Provisioning::NotNewUser) { Provisioning.call(link: @link, registration_method: "email") { user } }
        end
      end
      assert_equal [ 1, 0 ], [ @link.reload.remaining_uses, @link.used_count ]
    end

    test "別のリンクを使っても、組織を抜けた後でも、1人が作れるテナントは1つだけ" do
      user = create_user("一度だけ")
      Provisioning.call(link: @link, registration_method: "email") { user }
      user.organization_memberships.delete_all
      other = OrganizationSignupLink.create!(admin_name: "別", ai_usage_policy: ai_usage_policies(:browser), created_by_user: users(:two))
      assert_raises(Provisioning::NotNewUser) { Provisioning.call(link: other, registration_method: "email") { user } }
      assert_raises(ActiveRecord::RecordNotUnique) do
        OrganizationReservation.transaction(requires_new: true) do
          other.organization_reservations.create!(admin_name: "重複", ai_usage_policy: other.ai_usage_policy, created_by_user: users(:two), registrant_user: user)
        end
      end
    end

    test "途中で失敗すると、利用者・テナント・回数のすべてを取り消す" do
      original = OrganizationMembership.method(:create!)
      OrganizationMembership.define_singleton_method(:create!) { |*| raise ActiveRecord::RecordInvalid.new(OrganizationMembership.new) }
      begin
        assert_no_difference [ "User.count", "Organization.count", "OrganizationReservation.count" ] do
          assert_raises(ActiveRecord::RecordInvalid) do
            OrganizationSignupLink.transaction(requires_new: true) { Provisioning.call(link: @link, registration_method: "email") { create_user("失敗") } }
          end
        end
      ensure
        OrganizationMembership.define_singleton_method(:create!, original)
      end
      assert_equal [ 1, 0 ], [ @link.reload.remaining_uses, @link.used_count ]
    end

    private

    def create_user(name)
      User.create!(email: "signup-#{SecureRandom.hex(6)}@example.com", password: SecureRandom.hex(16), display_name: name)
    end
  end
end
