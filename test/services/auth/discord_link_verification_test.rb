require "test_helper"

class DiscordLinkVerificationTest < ActiveSupport::TestCase
  setup { @user = users(:one) }

  test "確認では使用済みにせず、一度だけ使える" do
    authentication, token = issue!
    assert_equal [ @user.email, @user ], [ authentication.email, authentication.user ]
    assert_not_includes authentication.reload.attributes.values.map(&:to_s), token
    2.times { Auth::DiscordLinkVerification.check!(@user, token) }
    Auth::DiscordLinkVerification.consume!(@user, token)
    assert authentication.reload.used_at?
    assert_invalid token
  end

  test "期限切れと、文字列でない値と、別の利用者の値を断る" do
    _, token = issue!
    [ nil, "", "unknown", [ token ], { "a" => token } ].each { |value| assert_invalid value }
    assert_invalid token, user: users(:two)
    travel(Auth::MagicLinks::AUTHENTICATION_TOKEN_TTL + 1.second) { assert_invalid token }
    Auth::DiscordLinkVerification.consume!(@user, token)
  end

  test "送り直すと前の値は無効になる" do
    _, previous = issue!
    _, latest = issue!
    assert_invalid previous
    Auth::DiscordLinkVerification.check!(@user, latest)
  end

  test "送信後にメールアドレスを変更すると、前のアドレスに届いた値は無効になる" do
    _, token = issue!
    @user.update!(email: "changed-address@example.com")
    assert_invalid token
  end

  test "ログイン用のリンクの値は連携に使えない" do
    token = "login-token"
    EmailAuthentication.create!(email: @user.email, token: Digest::SHA256.hexdigest(token), purpose: "login", expires_at: 1.hour.from_now)
    assert_invalid token
  end

  test "連携済みの利用者には作らない" do
    DiscordAccount.create!(user: @user, discord_user_id: "42", username: "maru", display_name: "丸山")
    error = assert_raises(Auth::Failure) { issue! }
    assert_equal :discord_account_already_linked, error.code
  end

  private

  def issue!
    Auth::DiscordLinkVerification.issue!(@user)
  end

  def assert_invalid(token, user: @user)
    %i[check! consume!].each do |method|
      error = assert_raises(Auth::Failure) { Auth::DiscordLinkVerification.public_send(method, user, token) }
      assert_equal :discord_link_invalid, error.code
    end
  end
end
