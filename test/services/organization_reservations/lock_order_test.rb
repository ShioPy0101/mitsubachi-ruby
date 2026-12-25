require "test_helper"
require "test_helpers/lock_race_helper"

module OrganizationReservations
  # 招待コードの利用と、予約の取り消し・再発行が重なる場合。ロックの順が逆だと、管理者の操作が先に並んだときに
  # 互いに待ち合い、PostgreSQL がどちらかを ActiveRecord::Deadlocked で失敗させる。
  class LockOrderTest < ActiveSupport::TestCase
    include LockRaceHelper

    self.use_transactional_tests = false

    setup do
      @suffix = SecureRandom.hex(4)
      @reservation = OrganizationReservation.create!(admin_name: "race-#{@suffix}", organization_name: "race-#{@suffix}",
        ai_usage_policy: ai_usage_policies(:gemini), created_by_user: users(:two))
      @invite = InviteIssuer.call(reservation: @reservation, actor: users(:two), expires_at: nil)
      @user = User.create!(email: "race-#{@suffix}@example.com", password: SecureRandom.hex(16), display_name: "競合#{@suffix}")
    end

    teardown do
      invites = OrganizationInvite.where(organization_reservation: @reservation)
      EmailAuthentication.where(organization_invite: invites).delete_all
      invites.delete_all
      @reservation.delete
      organizations = Organization.where(name: "race-#{@suffix}")
      OrganizationMembership.where(organization: organizations).delete_all
      @user.delete
      organizations.delete_all
    end

    USES = %i[accept verify].freeze
    ADMIN_OPERATIONS = %i[cancel reissue].freeze

    USES.product(ADMIN_OPERATIONS).each do |use, operation|
      test "#{operation} が先なら #{use} は無効な招待として断られ、組織を作らない" do
        token = registration_token if use == :verify
        admin, used = race(admin_task(operation), use_task(use, token))
        assert_not_kind_of Exception, admin
        assert_includes [ OrganizationInvitations::AcceptanceService::Failure, Auth::MagicLinks::Failure ], used.class
        assert_equal :invitation_revoked, used.code
        assert_equal 0, created_organizations
        assert_equal(operation == :cancel ? "cancelled" : "pending", @reservation.reload.status)
        assert_equal(operation == :cancel ? 0 : 1, @reservation.organization_invites.where(revoked_at: nil).count)
      end

      test "#{use} が先なら組織を1つ作り、#{operation} は完了した予約として断られる" do
        token = registration_token if use == :verify
        used, admin = race(use_task(use, token), admin_task(operation))
        assert_not_kind_of Exception, used
        assert_includes [ InviteIssuer::Unavailable, Cancellation::Unavailable ], admin.class
        assert_equal 1, created_organizations
        assert_equal "completed", @reservation.reload.status
        assert_equal "used", @invite.reload.status
      end
    end

    test "登録の申し込みと取り消しが重なっても待ち合わず、取り消した招待では申し込めない" do
      request = -> { Auth::MagicLinks.new.request_registration(email: @user.email, invite_code: @invite.code) }
      admin, requested = race(admin_task(:cancel), request)
      assert_not_kind_of Exception, admin
      assert_kind_of Auth::MagicLinks::Failure, requested
      assert_equal :invitation_revoked, requested.code
    end

    private

    # 予約の行をほかの接続が持っている間に、2つの処理を渡した順に並ばせる。
    def race(*tasks)
      race_behind(-> { OrganizationReservation.lock.find(@reservation.id) }, *tasks)
    end

    def registration_token
      Auth::MagicLinks.new.request_registration(email: @user.email, invite_code: @invite.code).token
    end

    def use_task(use, token)
      if use == :verify
        -> { Auth::MagicLinks.new.verify(token, expected_purpose: "registration") }
      else
        -> { OrganizationInvitations::AcceptanceService.call(token: @invite.code, user: User.find(@user.id)) }
      end
    end

    def admin_task(operation)
      reservation = -> { OrganizationReservation.find(@reservation.id) }
      if operation == :cancel
        -> { Cancellation.call(reservation: reservation.call) }
      else
        -> { InviteIssuer.call(reservation: reservation.call, actor: users(:two), expires_at: nil) }
      end
    end

    def created_organizations
      Organization.where(name: "race-#{@suffix}").count
    end
  end
end
