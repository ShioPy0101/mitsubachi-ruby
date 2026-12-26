require "test_helper"

class OrganizationSignupLinkTest < ActiveSupport::TestCase
  test "無効化・期限切れ・残り0回を別の状態として区別し、一覧の絞り込みとも一致する" do
    links = {
      "active" => [ build(remaining_uses: 1), build(remaining_uses: nil, expires_at: 1.day.from_now) ],
      "exhausted" => [ build(remaining_uses: 0) ],
      "expired" => [ build(remaining_uses: 0, expires_at: 1.minute.ago) ],
      "revoked" => [ build(remaining_uses: 0, revoked_at: Time.current), build(remaining_uses: 3, expires_at: 1.minute.ago, revoked_at: Time.current) ]
    }
    links.each do |status, expected|
      expected.each { |link| assert_equal status, link.status }
      assert_equal expected.map(&:id).sort, OrganizationSignupLink.with_status(status).ids.sort
    end
  end

  test "回数の消費は累計を増やし、無制限のままなら残り回数を持たない" do
    limited = build(remaining_uses: 2)
    limited.consume!
    assert_equal [ 1, 1 ], [ limited.remaining_uses, limited.used_count ]
    unlimited = build(remaining_uses: nil)
    unlimited.consume!
    assert_equal [ nil, 1 ], [ unlimited.remaining_uses, unlimited.used_count ]
  end

  test "登録方法は既定で両方を許可し、決まった値だけを受け付ける" do
    link = build(remaining_uses: 1)
    assert_equal [ true, true ], %w[email x_twitter].map { |method| link.accepts?(method) }
    link.registration_method = "x_twitter"
    assert_equal [ false, true ], %w[email x_twitter].map { |method| link.accepts?(method) }
    link.ensure_available!(registration_method: nil)
    assert_equal :method_not_allowed, assert_raises(OrganizationSignupLink::Unavailable) { link.ensure_available!(registration_method: "email") }.reason
    link.registration_method = "password"
    assert_not link.valid?
  end

  test "残り回数は DB でも負にできない" do
    link = build(remaining_uses: 0)
    assert_raises(ActiveRecord::CheckViolation) do
      OrganizationSignupLink.transaction(requires_new: true) { link.update_columns(remaining_uses: -1) }
    end
  end

  private

  def build(**attributes)
    OrganizationSignupLink.create!(admin_name: "公開", ai_usage_policy: ai_usage_policies(:browser), created_by_user: users(:two), **attributes)
  end
end
