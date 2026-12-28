require "test_helper"

class DiscordAuthenticationRequestTest < ActiveSupport::TestCase
  test "正しい state で一度だけ値を取り出せ、使用後は code_verifier を残さない" do
    token = issue!(user: users(:one))
    row = DiscordAuthenticationRequest.sole
    [ token, "state", "verifier" ].each { |value| assert_not_includes row.attributes.values.map(&:to_s), value }
    consumed = consume(token)
    assert_equal [ "verifier", nil, users(:one).id, nil ], consumed.to_h.values
    assert_nil row.reload.code_verifier_ciphertext
    assert_nil consume(token)
  end

  test "state が違う要求は、正しい state でもやり直せない" do
    token = issue!
    assert_nil consume(token, state: "wrong")
    assert_nil consume(token)
  end

  test "期限切れと文字列でない値を受け付けない" do
    token = issue!
    [ nil, [ "state" ], { "a" => "b" } ].each { |value| assert_nil consume(token, state: value) }
    travel(DiscordAuthenticationRequest::TTL + 1.second) { assert_nil consume(token) }
  end

  test "登録と連携を1つの認証で兼ねられない" do
    link = OrganizationSignupLink.create!(admin_name: "公開", ai_usage_policy: ai_usage_policies(:browser), created_by_user: users(:two))
    assert_raises(ActiveRecord::CheckViolation) do
      DiscordAuthenticationRequest.transaction(requires_new: true) { issue!(user: users(:one), organization_signup_link: link) }
    end
  end

  private

  def issue!(**options)
    DiscordAuthenticationRequest.issue!(state: "state", code_verifier: "verifier", **options)
  end

  def consume(token, state: "state")
    DiscordAuthenticationRequest.consume!(token: token, state: state)
  end
end
