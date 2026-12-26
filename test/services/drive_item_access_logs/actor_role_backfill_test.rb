require "test_helper"

class DriveItemAccessLogs::ActorRoleBackfillTest < ActiveSupport::TestCase
  setup do
    @user = users(:one)
    # 現在の role を根拠にしていないことを確かめるため、履歴とは独立して system_admin にしておく。
    @user.update!(role: :system_admin)
    @base = Time.zone.parse("2026-09-01 00:00:00")
  end

  test "両端の role 変更で system_admin だったと分かる期間だけに印を付ける" do
    change_role(0, "member", "system_admin")
    change_role(10, "system_admin", "member")
    change_role(20, "member", "system_admin")
    before, during, near_end, after, open_ended = [ -1, 5, 10 - (30.0 / 3600), 15, 25 ].map { |hours| access(hours) }
    recorded = access(6, actor_system_admin: false)
    other_user = access(5, user: users(:two))

    assert_no_changes -> { DriveItemAccessLog.order(:id).pluck(:actor_system_admin) } do
      assert_equal 1, backfill.fetch(:system_admin)
    end
    remaining = DriveItemAccessLog.where(actor_kind: "user", actor_system_admin: nil).count - 1
    assert_equal({ system_admin: 1, unknown: remaining }, backfill(dry_run: false))

    assert_equal true, during.reload.actor_system_admin
    assert_equal false, recorded.reload.actor_system_admin
    [ before, near_end, after, open_ended, other_user ].each { |log| assert_nil log.reload.actor_system_admin }
    assert_equal 0, backfill(dry_run: false).fetch(:system_admin)
  end

  test "role 変更の記録が前後でつながらない期間は不明のまま残す" do
    change_role(0, "member", "system_admin")
    change_role(10, "member", "system_admin")
    log = access(5)

    assert_equal 0, backfill(dry_run: false).fetch(:system_admin)
    assert_nil log.reload.actor_system_admin
  end

  private

  def backfill(...)
    DriveItemAccessLogs::ActorRoleBackfill.new.call(...)
  end

  def change_role(hours, from, to)
    OperationLog.create!(
      operation_type: "user.updated", actor_user: users(:two), target_type: "User", target_id: @user.id,
      change_set: { role: [ from, to ] }, occurred_at: @base + hours.hours
    )
  end

  def access(hours, user: @user, actor_system_admin: nil)
    DriveItemAccessLog.create!(
      organization: user.organization, user: user, action: "download", occurred_at: @base + hours.hours,
      actor_system_admin: actor_system_admin, ip_address: "203.0.113.40", request_id: "backfill"
    )
  end
end
