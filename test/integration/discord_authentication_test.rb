require "test_helper"

class DiscordAuthenticationTest < ActionDispatch::IntegrationTest
  PATH = "/api/v1/auth/discord"
  SETTINGS = { "DISCORD_CLIENT_ID" => "client", "DISCORD_CLIENT_SECRET" => "secret", "FRONTEND_URL" => "https://front.example" }.freeze

  setup do
    Rails.cache.clear
    @environment = ENV.to_h.slice(*SETTINGS.keys)
    ENV.update(SETTINGS)
    @link = OrganizationSignupLink.create!(admin_name: "公開", ai_usage_policy: ai_usage_policies(:gemini), audio_only_uploads: true, remaining_uses: 2,
      created_by_user: users(:two))
    @profile = Discord::Client::Profile.new(id: "42", username: "maru", display_name: "丸山")
    stub_discord { @profile }
  end

  teardown do
    Discord::Client.define_method(:fetch_profile, @original)
    SETTINGS.each_key { |key| ENV[key] = @environment[key] }
  end

  test "招待リンクから初めて認証すると、テナントを作って Cookie セッションを始める" do
    assert_difference -> { Organization.count } => 1, -> { User.count } => 1 do
      authenticate!(invite_code: @link.code)
    end
    assert_response :ok
    created = response.parsed_body.fetch("created_organization")
    assert_equal "丸山の組織", created["name"]
    assert_equal [ nil, "丸山" ], response.parsed_body.fetch("user").values_at("email", "display_name")
    organization = Organization.find(created["id"])
    user = organization.users.sole
    assert user.active_membership_for(organization).organization_admin?
    assert_equal [ ai_usage_policies(:gemini), true ], [ organization.ai_usage_policy, organization.audio_only_uploads ]
    assert_equal %w[42 maru 丸山], user.discord_account.values_at(:discord_user_id, :username, :display_name)
    assert_equal [ 1, 1 ], [ @link.reload.remaining_uses, @link.used_count ]

    get "/api/v1/me"
    assert_response :ok
    assert_equal [ nil, "maru" ], response.parsed_body.fetch("data").values_at("email", "discord_username")
    log = OperationLog.find_by!(operation_type: "auth.registration_verified", actor_user: user)
    assert_equal "discord", log.metadata["provider"]
    assert_equal @link.id, OperationLog.find_by!(operation_type: "organization.created", organization: organization).metadata["organization_signup_link_id"]
  end

  test "登録済みの Discord アカウントは、どこから始めてもログインになり、回数もテナントも増えない" do
    authenticate!(invite_code: @link.code)
    user = DiscordAccount.sole.user
    user.update!(display_name: "サービスでの名前")
    # ユーザー名と表示名が変わっても、ID が同じなら同じ人。
    @profile = @profile.with(username: "renamed", display_name: "改名")
    [ @link.code, nil ].each do |code|
      reset!
      assert_no_difference [ "Organization.count", "User.count" ] do
        authenticate!(invite_code: code)
      end
      assert_response :ok
      assert_nil response.parsed_body["created_organization"]
      assert_equal user.id, response.parsed_body.dig("user", "id")
    end
    assert_equal [ 1, 1 ], [ @link.reload.remaining_uses, @link.used_count ]
    assert_equal %w[renamed 改名], user.reload.discord_account.values_at(:username, :display_name)
    assert_equal "サービスでの名前", user.display_name
    assert OperationLog.exists?(operation_type: "auth.login_succeeded", actor_user: user)

    # 同じユーザー名を取得し直した別の人は、別のアカウント。
    @profile = Discord::Client::Profile.new(id: "43", username: "renamed", display_name: "別人")
    reset!
    authenticate!
    assert_failure :unauthorized, "discord_account_not_registered"
  end

  test "メールアドレスのみのリンクでは、Discord での登録を開始でも確定でも断る" do
    state = start!(invite_code: @link.code)
    @link.update!(registration_method: "email")
    assert_no_difference [ "User.count", "Organization.count" ] do
      callback!(state)
    end
    assert_failure :unauthorized, "invitation_method_not_allowed"
    post PATH, params: { invite_code: @link.code }, as: :json
    assert_failure :unauthorized, "invitation_method_not_allowed"
    assert_equal 0, @link.reload.used_count
  end

  test "Discord のみのリンクで登録でき、その後にリンクの設定が変わってもログインできる" do
    @link.update!(registration_method: "discord")
    authenticate!(invite_code: @link.code)
    assert_response :ok
    user_id = response.parsed_body.dig("user", "id")
    # 認可画面へ移動した後に設定が変わっても、登録済みなら通常のログインになる。
    reset!
    state = start!(invite_code: @link.code)
    @link.reload.update!(registration_method: "email")
    callback!(state)
    assert_equal user_id, response.parsed_body.dig("user", "id")
    reset!
    authenticate!
    assert_response :ok
  end

  test "招待リンクを使わない未登録のアカウントは、登録せずに断る" do
    assert_no_difference [ "User.count", "Organization.count", "DiscordAccount.count" ] do
      authenticate!
    end
    assert_failure :unauthorized, "discord_account_not_registered"
    get "/api/v1/me"
    assert_response :unauthorized
  end

  test "停止中の利用者と所属の無い利用者はログインできない" do
    authenticate!(invite_code: @link.code)
    user = DiscordAccount.sole.user
    user.update!(suspended_at: Time.current)
    reset!
    authenticate!(invite_code: @link.code)
    assert_failure :unauthorized, "user_suspended"
    user.update!(suspended_at: nil)
    user.organization_memberships.sole.update!(status: :suspended)
    reset!
    authenticate!(invite_code: @link.code)
    assert_failure :forbidden, "organization_membership_required"
    assert_equal 1, @link.reload.used_count
  end

  test "認証の途中でリンクが使えなくなれば、利用者も作らない" do
    { { remaining_uses: 0 } => "invitation_exhausted", { revoked_at: Time.current } => "invitation_revoked" }.each do |attributes, code|
      state = start!(invite_code: @link.code)
      @link.reload.update!(attributes)
      assert_no_difference [ "User.count", "Organization.count" ] do
        callback!(state)
      end
      assert_failure :unauthorized, code
      post PATH, params: { invite_code: @link.code }, as: :json
      assert_failure :unauthorized, code
      @link.update!(remaining_uses: 2, revoked_at: nil)
    end
  end

  test "照合値が違う・別のブラウザ・期限切れ・二度目の送信を断る" do
    start!(invite_code: @link.code)
    callback!("wrong")
    assert_failure :unauthorized, "discord_authorization_failed"

    state = start!(invite_code: @link.code)
    reset!
    callback!(state)
    assert_failure :unauthorized, "discord_authorization_failed"

    state = start!(invite_code: @link.code)
    travel(11.minutes) { callback!(state) }
    assert_failure :unauthorized, "discord_authorization_failed"

    # 失敗した照合値は使い直せない。
    state = start!(invite_code: @link.code)
    callback!(state, code: nil)
    assert_response :unauthorized
    callback!(state)
    assert_failure :unauthorized, "discord_authorization_failed"
    assert_equal 0, @link.reload.used_count
  end

  test "確定した後に、確定する前の Cookie を送り直しても使えない" do
    calls = 0
    stub_discord { calls += 1; @profile }
    state = start!(invite_code: @link.code)
    before = cookies["_mitsubachi_ruby_session"]
    callback!(state)
    assert_response :ok
    request = DiscordAuthenticationRequest.sole
    assert request.used_at
    assert_nil request.code_verifier_ciphertext

    cookies["_mitsubachi_ruby_session"] = before
    callback!(state)
    assert_failure :unauthorized, "discord_authorization_failed"
    assert_equal [ 1, 1 ], [ calls, @link.reload.used_count ]
  end

  test "Cookie と DB のどちらにも、照合する値をそのまま残さない" do
    state = start!(invite_code: @link.code)
    row = DiscordAuthenticationRequest.sole
    token = session[:discord_authentication]
    assert_kind_of String, token
    [ state, token ].each { |value| assert_not_includes row.attributes.to_json, value }
  end

  test "期限を過ぎた途中の状態だけを消す" do
    start!
    DiscordAuthenticationRequest.sole.update!(expires_at: 1.minute.ago)
    start!
    DiscordAuthenticationRequestCleanupJob.perform_now
    assert DiscordAuthenticationRequest.sole.expires_at.future?
  end

  test "Discord が認可コードを断った場合と、Discord と通信できない場合を区別する" do
    stub_discord { raise Discord::Client::Rejected }
    authenticate!(invite_code: @link.code)
    assert_failure :unauthorized, "discord_authorization_failed"
    stub_discord { raise Discord::Client::Unavailable, "token status=503" }
    authenticate!(invite_code: @link.code)
    assert_failure :service_unavailable, "discord_unavailable"
    assert_equal 2, @link.reload.remaining_uses
  end

  test "個別の招待コードとログイン中の利用者は、Discord での登録を始められない" do
    invite = OrganizationInvite.create!(organization: organizations(:one), code: "individual", expires_at: 1.day.from_now)
    post PATH, params: { invite_code: invite.code }, as: :json
    assert_failure :unauthorized, "invalid_invitation"
    sign_in_with_magic_link(users(:one))
    post PATH, params: { invite_code: @link.code }, as: :json
    assert_failure :conflict, "new_users_only"
  end

  test "認証情報が無い環境では無効だと伝える" do
    get PATH
    assert_equal({ "enabled" => true }, response.parsed_body)
    ENV["DISCORD_CLIENT_SECRET"] = ""
    get PATH
    assert_equal({ "enabled" => false }, response.parsed_body)
    post PATH, as: :json
    assert_failure :service_unavailable, "discord_unavailable"
  end

  test "Discord で登録した利用者のメールアドレスの初回登録にも、直前の Discord での認証を求める" do
    authenticate!(invite_code: @link.code)
    travel 11.minutes do
      post "/api/v1/me/email_change", params: { email: "first@example.com" }, as: :json
      assert_failure :forbidden, "reauthentication_required"
      authenticate!
      assert_response :ok
      post "/api/v1/me/email_change", params: { email: "first@example.com" }, as: :json
      assert_response :ok
    end
  end

  test "IP ごとに制限する" do
    20.times { post PATH, as: :json }
    assert_response :ok
    post PATH, as: :json
    assert_failure :too_many_requests, "rate_limited"
  end

  test "システム管理の画面で、メールアドレスの無い利用者を Discord のユーザー名で探せる" do
    authenticate!(invite_code: @link.code)
    user = DiscordAccount.sole.user
    users(:two).update!(role: :system_admin)
    sign_in_with_magic_link(users(:two))
    %w[maru 丸山].each do |query|
      get "/api/v1/admin/users", params: { q: query }
      assert_equal [ [ user.id, nil, "maru" ] ], response.parsed_body.fetch("data").map { |row| row.values_at("id", "email", "discord_username") }
    end
    get "/api/v1/system_admin/organization_signup_links/#{@link.id}/organizations"
    assert_equal({ "id" => user.id, "email" => nil, "discord_username" => "maru", "display_name" => "丸山" }, response.parsed_body.dig("data", 0, "registrant"))
    get "/api/v1/system_admin/organizations/#{user.organization_id}/memberships"
    assert_equal "maru", response.parsed_body.dig("data", 0, "discord_username")
    get "/api/v1/admin/dashboard"
    assert_response :ok
  end

  private

  # 外部と通信しない。URL の組み立てと応答の解釈は Discord::ClientTest で確かめる。
  def stub_discord(&profile)
    @original ||= Discord::Client.instance_method(:fetch_profile)
    Discord::Client.define_method(:fetch_profile) { |**| profile.call }
  end

  def start!(invite_code: nil)
    post PATH, params: { invite_code: invite_code }.compact, as: :json
    assert_response :ok
    query = URI.decode_www_form(URI(response.parsed_body.fetch("authorization_url")).query).to_h
    assert_equal "https://front.example/auth/discord/callback", query["redirect_uri"]
    query.fetch("state")
  end

  def callback!(state, code: "code")
    post "#{PATH}/callback", params: { state: state, code: code }, as: :json
  end

  def authenticate!(**options)
    callback!(start!(**options))
  end

  def assert_failure(status, code)
    assert_response status
    assert_equal code, response.parsed_body.dig("error", "code")
  end
end
