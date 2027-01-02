require "test_helper"

class LoginCodeTest < ActionDispatch::IntegrationTest
  setup { Rails.cache.clear }

  def request_code(user)
    post "/api/v1/auth/login", params: { email: user.email }
    assert_response :ok
    EmailAuthentication.where(email: user.email, purpose: "login").order(:id).last
  end

  def error_code = response.parsed_body.dig("error", "code")

  test "申し込んだブラウザは確認コードでログインでき、同じメールのリンクは使えなくなる" do
    authentication = request_code(users(:one))
    code = authentication.login_code
    assert_match(/\A\d{8}\z/, code)

    # メールからの貼り付けで空白が入っても受け付ける。
    post "/api/v1/auth/login/code", params: { code: " #{code.scan(/.{4}/).join(" ")} " }
    assert_response :ok
    assert authentication.reload.used_at
    get "/api/v1/me"
    assert_response :ok

    post "/api/v1/auth/login/verify", params: { token: authentication.delivery_token }
    assert_response :unauthorized
  end

  test "ほかのブラウザからは正しい確認コードでもログインできず、試した回数にも数えない" do
    authentication = request_code(users(:one))
    other = open_session
    other.post "/api/v1/auth/login/code", params: { code: authentication.login_code }
    assert_equal 401, other.response.status
    assert_nil authentication.reload.used_at
    assert_equal 0, authentication.code_attempts
  end

  test "間違えられるのは5回までで、その後もリンクではログインできる" do
    authentication = request_code(users(:one))
    wrong = authentication.login_code == "00000000" ? "00000001" : "00000000"
    EmailAuthentication::LOGIN_CODE_MAX_ATTEMPTS.times do
      post "/api/v1/auth/login/code", params: { code: wrong }
      assert_response :unauthorized
      assert_equal "invalid_login_code", error_code
    end
    assert_equal EmailAuthentication::LOGIN_CODE_MAX_ATTEMPTS, authentication.reload.code_attempts

    post "/api/v1/auth/login/code", params: { code: authentication.login_code }
    assert_response :unauthorized
    post "/api/v1/auth/login/verify", params: { token: authentication.delivery_token }
    assert_response :ok
  end

  test "送り直すと前の確認コードは使えず、期限が切れた確認コードも使えない" do
    previous = request_code(users(:one)).login_code
    current = request_code(users(:one))
    post "/api/v1/auth/login/code", params: { code: previous }
    assert_response :unauthorized

    travel 16.minutes do
      post "/api/v1/auth/login/code", params: { code: current.login_code }
      assert_response :unauthorized
    end
  end

  test "申し込み後に停止された利用者はログインできない" do
    authentication = request_code(users(:one))
    users(:one).update!(suspended_at: Time.current)
    post "/api/v1/auth/login/code", params: { code: authentication.login_code }
    assert_response :unauthorized
  end

  test "未登録のアドレスでも応答は変わらず、申し込んでいないブラウザと同じ理由で断る" do
    post "/api/v1/auth/login", params: { email: "nobody@example.com" }
    assert_response :ok
    post "/api/v1/auth/login/code", params: { code: "12345678" }
    assert_equal "invalid_login_code", error_code

    reset!
    post "/api/v1/auth/login/code", params: { code: "12345678" }
    assert_response :unauthorized
    assert_equal "invalid_login_code", error_code
  end
end
