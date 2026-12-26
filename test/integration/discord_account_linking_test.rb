require "test_helper"
require "test_helpers/discord_authentication_helper"

class DiscordAccountLinkingTest < ActionDispatch::IntegrationTest
  include DiscordAuthenticationHelper

  setup do
    @user = users(:one)
    sign_in_with_magic_link(@user)
  end

  test "メールの利用者が連携すると、所属を変えずにどちらの方法でもログインできる" do
    memberships = @user.organization_memberships.order(:id).map(&:attributes)
    assert_no_difference [ "User.count", "Organization.count" ] do
      link!
    end
    assert_response :ok
    assert_equal [ true, nil ], response.parsed_body.values_at("linked", "created_organization")
    assert_equal %w[42 maru 丸山], @user.reload.discord_account.values_at(:discord_user_id, :username, :display_name)
    assert_equal memberships, @user.organization_memberships.order(:id).map(&:attributes)
    log = OperationLog.find_by!(operation_type: "user.discord_account_linked", actor_user: @user)
    assert_not_includes [ log.change_set, log.metadata ].to_json, "maru"

    # 連携した後も同じセッションのまま使える。
    get "/api/v1/me"
    assert_equal [ @user.email, "maru" ], response.parsed_body.fetch("data").values_at("email", "discord_username")

    reset!
    authenticate!
    assert_equal @user.id, response.parsed_body.dig("user", "id")
    reset!
    sign_in_with_magic_link(@user)
    get "/api/v1/me"
    assert_response :ok
  end

  test "ログインしていないか、ログインから10分を過ぎていれば、連携も解除も断る" do
    DiscordAccount.create!(user: @user, discord_user_id: "42", username: "maru", display_name: "丸山")
    travel 11.minutes do
      post LINK_PATH, as: :json
      assert_failure :forbidden, "reauthentication_required"
      delete LINK_PATH, as: :json
      assert_failure :forbidden, "reauthentication_required"
      sign_in_with_magic_link(@user)
      delete LINK_PATH, as: :json
      assert_response :no_content
    end
    reset!
    [ :post, :delete ].each do |method|
      public_send(method, LINK_PATH, as: :json)
      assert_failure :unauthorized, "unauthorized"
    end
  end

  test "始めた利用者と違う利用者か、ログアウトした後では確定できない" do
    # 途中の状態の ID が漏れて、別の利用者のセッションで使われた場合。サーバーが覚えている利用者と比べ、Discord と通信する前に断る。
    state = start!(path: LINK_PATH)
    client = Class.new { def fetch_profile(**) = raise("Discord と通信しようとしました") }.new
    error = assert_raises(Auth::Failure) do
      Auth::DiscordAuthentication.new(client: client).complete(request_token: session[:discord_authentication], state: state, code: "code", current_user: users(:two))
    end
    assert_equal :discord_authorization_failed, error.code

    state = start!(path: LINK_PATH)
    delete "/api/v1/logout"
    callback!(state)
    assert_failure :unauthorized, "discord_authorization_failed"
    assert_equal 0, DiscordAccount.count
  end

  test "別の利用者が使っている Discord アカウントは連携できず、2人をまとめない" do
    DiscordAccount.create!(user: users(:two), discord_user_id: "42", username: "maru", display_name: @user.display_name.to_s.presence || "同名")
    assert_no_difference [ "User.count", "DiscordAccount.count" ] do
      link!
    end
    assert_failure :conflict, "discord_account_taken"
    assert_equal users(:two), DiscordAccount.sole.user
    assert OperationLog.exists?(operation_type: "auth.discord_verification_failed", actor_user: @user, result: "failure")
  end

  test "名前が同じだけの Discord アカウントでは、既存の利用者としてログインできない" do
    @profile = @profile.with(username: @user.name.to_s, display_name: @user.display_name.to_s)
    reset!
    authenticate!
    assert_failure :unauthorized, "discord_account_not_registered"
    assert_nil @user.reload.discord_account
  end

  test "連携済みの利用者は、解除するまで別の Discord アカウントを連携できない" do
    state = start!(path: LINK_PATH)
    DiscordAccount.create!(user: @user, discord_user_id: "1", username: "old", display_name: "前のアカウント")
    callback!(state)
    assert_failure :conflict, "discord_account_already_linked"
    post LINK_PATH, as: :json
    assert_failure :conflict, "discord_account_already_linked"
    assert_equal "1", @user.reload.discord_account.discord_user_id

    delete LINK_PATH, as: :json
    assert_response :no_content
    link!
    assert_response :ok
    assert_equal "42", @user.reload.discord_account.discord_user_id
  end

  test "解除すると、その Discord アカウントではログインできなくなる" do
    link!
    delete LINK_PATH, as: :json
    assert_response :no_content
    assert_equal 0, DiscordAccount.count
    assert OperationLog.exists?(operation_type: "user.discord_account_unlinked", actor_user: @user)
    delete LINK_PATH, as: :json
    assert_failure :not_found, "discord_account_not_linked"
    reset!
    authenticate!
    assert_failure :unauthorized, "discord_account_not_registered"
  end

  test "Discord だけの利用者は、メールアドレスを確認するまで連携を解除できない" do
    user = register_with_discord!
    delete LINK_PATH, as: :json
    assert_failure :conflict, "last_login_method"

    change = UserEmailChanges::RequestService.new(user: user, email: "added@example.com").call
    delete LINK_PATH, as: :json
    assert_failure :conflict, "last_login_method"

    post "/api/v1/me/email_change/verify", params: { token: change.token }, as: :json
    assert_response :ok
    delete LINK_PATH, as: :json
    assert_response :no_content
    reset!
    sign_in_with_magic_link(user.reload)
    get "/api/v1/me"
    assert_equal [ "added@example.com", nil ], response.parsed_body.fetch("data").values_at("email", "discord_username")
  end

  test "Discord だけの利用者も、招待を承諾して別の組織に参加できる" do
    user = register_with_discord!
    own = user.organizations.sole
    invite = OrganizationInvite.create!(organization: organizations(:one), code: "join-with-discord", expires_at: 1.day.from_now)
    assert_no_difference [ "User.count", "DiscordAccount.count" ] do
      post "/api/v1/organization_invitations/#{invite.code}/accept", as: :json
    end
    assert_response :ok
    assert_equal [ own.id, organizations(:one).id ].sort, user.organization_memberships.active.pluck(:organization_id).sort
  end

  test "認証情報が無い環境では連携を始められないが、解除はできる" do
    DiscordAccount.create!(user: @user, discord_user_id: "42", username: "maru", display_name: "丸山")
    ENV["DISCORD_CLIENT_SECRET"] = ""
    post LINK_PATH, as: :json
    assert_failure :service_unavailable, "discord_unavailable"
    delete LINK_PATH, as: :json
    assert_response :no_content
  end

  private

  def link!
    authenticate!(path: LINK_PATH)
  end

  def register_with_discord!
    link = OrganizationSignupLink.create!(admin_name: "公開", ai_usage_policy: ai_usage_policies(:browser), registration_method: "discord", created_by_user: users(:two))
    reset!
    @profile = @profile.with(id: "77", display_name: "Discordの利用者")
    authenticate!(invite_code: link.code)
    assert_response :ok
    User.find(response.parsed_body.dig("user", "id"))
  end
end
