require "test_helper"
require "test_helpers/discord_authentication_helper"

class DiscordLinkVerificationIntegrationTest < ActionDispatch::IntegrationTest
  include ActionMailer::TestHelper
  include DiscordAuthenticationHelper

  VERIFICATION_PATH = "#{LINK_PATH}/verification"

  setup do
    @user = users(:one)
    sign_in_with_magic_link(@user)
  end

  test "ログインから時間が経っていても、メールのリンクから本人確認をして連携できる" do
    travel 1.hour do
      token = request_link!
      # スキャナーなどが先に開いても、本人が使える。
      2.times do
        check!(token)
        assert_response :ok
        assert_equal({ "email" => @user.email }, response.parsed_body)
      end
      assert_equal 0, DiscordAuthenticationRequest.count
      assert_equal 0, DiscordAccount.count

      callback!(start!(path: LINK_PATH, token: token))
      assert_response :ok
      assert_equal "42", @user.reload.discord_account.discord_user_id
      # ログインの時刻は新しくならず、ほかのログイン手段の変更には使えない。
      delete LINK_PATH, as: :json
      assert_failure :forbidden, "reauthentication_required"
    end
  end

  test "宛先を指定されても、登録済みのアドレスへ送る" do
    token = request_link!(params: { email: "attacker@example.com" })
    assert_equal [ @user.email ], ActionMailer::Base.deliveries.last.to
    assert_not_includes OperationLog.where(operation_type: "user.discord_account_link_requested").sole.to_json, token
  end

  test "リンクが無いか、使用済みか、期限切れなら連携を始められない" do
    [ nil, "unknown" ].each { |token| assert_link_refused(token) }
    token = request_link!
    start!(path: LINK_PATH, token: token)
    assert_link_refused(token)
    expired = request_link!
    travel(16.minutes) { assert_link_refused(expired) }
  end

  test "別の利用者のセッションと、ログインしていないブラウザでは使えない" do
    token = request_link!
    reset!
    check!(token)
    assert_failure :unauthorized, "unauthorized"
    post LINK_PATH, params: { token: token }, as: :json
    assert_failure :unauthorized, "unauthorized"
    post VERIFICATION_PATH, as: :json
    assert_failure :unauthorized, "unauthorized"

    sign_in_with_magic_link(users(:two))
    assert_link_refused(token)
    assert_nil EmailAuthentication.find_by!(purpose: "discord_link").used_at
  end

  test "連携用のリンクではログインも登録もできず、使用済みにもならない" do
    token = request_link!
    reset!
    %w[verify login/verify registration/verify].each do |path|
      post "/api/v1/auth/#{path}", params: { token: token }, as: :json
      assert_response :unauthorized, path
    end
    get "/api/v1/me"
    assert_response :unauthorized
    assert_nil EmailAuthentication.find_by!(purpose: "discord_link").used_at
  end

  test "メールを送信できなければ、理由を返して記録する" do
    original = Mail::TestMailer.instance_method(:deliver!)
    Mail::TestMailer.define_method(:deliver!) { |_| raise Net::SMTPServerBusy, "busy" }
    post VERIFICATION_PATH, as: :json
    assert_failure :unprocessable_content, "email_delivery_failed"
    assert_equal "確認メールを送信できませんでした。", response.parsed_body.dig("error", "message")
    assert SystemEvent.exists?(event_type: "mail.delivery_failed", related_user: @user)
    assert OperationLog.exists?(operation_type: "user.discord_account_link_failed", actor_user: @user, result: "failure")
  ensure
    Mail::TestMailer.define_method(:deliver!, original)
  end

  test "連携済みの利用者には送らず、同じ利用者への送信回数を制限する" do
    5.times { request_link! }
    assert_no_emails { post VERIFICATION_PATH, as: :json }
    assert_failure :too_many_requests, "rate_limited"

    travel 16.minutes do
      Rails.cache.clear
      DiscordAccount.create!(user: @user, discord_user_id: "42", username: "maru", display_name: "丸山")
      assert_no_emails { post VERIFICATION_PATH, as: :json }
      assert_failure :conflict, "discord_account_already_linked"
    end
  end

  private

  # @return [String] メールのリンクに含まれる値
  def request_link!(**options)
    assert_emails(1) { post VERIFICATION_PATH, as: :json, **options }
    assert_response :ok
    url = ActionMailer::Base.deliveries.last.text_part.decoded[%r{https://front\.example/settings/discord-link\?\S+}]
    URI.decode_www_form(URI(url).query).to_h.fetch("token")
  end

  def check!(token)
    post "#{VERIFICATION_PATH}/check", params: { token: token }, as: :json
  end

  def assert_link_refused(token)
    check!(token)
    assert_failure :gone, "discord_link_invalid"
    assert_no_difference("DiscordAuthenticationRequest.count") { post LINK_PATH, params: { token: token }, as: :json }
    assert_failure :gone, "discord_link_invalid"
  end
end
