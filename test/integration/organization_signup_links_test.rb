require "test_helper"

class OrganizationSignupLinksTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  PATH = "/api/v1/system_admin/organization_signup_links"

  setup do
    Rails.cache.clear
    @admin = users(:two)
    @admin.update!(role: :system_admin)
    @frontend_url = ENV["FRONTEND_URL"]
    ENV["FRONTEND_URL"] = "https://front.example"
  end

  teardown { ENV["FRONTEND_URL"] = @frontend_url }

  test "同じリンクから複数の新規利用者が、それぞれ独立したテナントを作る" do
    link = issue!(remaining_uses: 5, audio_only_uploads: true)
    assert_equal [ "active", 5, 0, nil ], link.values_at("status", "remaining_uses", "used_count", "expires_at")
    organizations = %w[丸山 鈴木].map.with_index do |name, index|
      reset!
      post "/api/v1/auth/invitations/check", params: { invite_code: link["code"] }, as: :json
      assert_response :no_content
      token = assert_no_difference [ "User.count", "Organization.count" ] do
        register!("founder-#{index}@example.com", link, display_name: name)
      end
      assert_equal 5 - index, OrganizationSignupLink.find(link["id"]).remaining_uses
      post "/api/v1/auth/verify", params: { token: token }, as: :json
      assert_response :ok
      created = response.parsed_body.fetch("created_organization")
      assert_equal "#{name}の組織", created["name"]
      organization = Organization.find(created["id"])
      assert_equal [ ai_usage_policies(:gemini), true ], [ organization.ai_usage_policy, organization.audio_only_uploads ]
      user = User.find_by!(email: "founder-#{index}@example.com")
      assert_equal [ organization ], user.organizations.to_a
      assert user.active_membership_for(organization).organization_admin?
      assert_equal link["id"], OperationLog.find_by!(operation_type: "organization.created", organization: organization).metadata["organization_signup_link_id"]

      post "/api/v1/auth/verify", params: { token: token }, as: :json
      assert_response :unauthorized
      organization
    end

    sign_in_with_magic_link(@admin)
    get "#{PATH}/#{link["id"]}"
    assert_equal [ 3, 2 ], data.values_at("remaining_uses", "used_count")
    get "#{PATH}/#{link["id"]}/organizations"
    assert_equal organizations.reverse.map(&:id), data.pluck("id")
    assert_equal "founder-1@example.com", data.first.dig("registrant", "email")
    get "/api/v1/system_admin/organization_reservations"
    assert_empty data
    get "/api/v1/system_admin/organization_reservations/#{OrganizationReservation.last.id}"
    assert_response :not_found
  end

  test "登録済みの利用者は使えず、同じ応答のままログイン用のリンクを受け取る" do
    link = issue!
    users(:one).update!(display_name: nil)
    reset!
    register!("brand-new@example.com", link)
    new_user_response = response.parsed_body
    assert_no_difference [ "Organization.count", "OrganizationReservation.count" ] do
      token = register!(users(:one).email, link, display_name: "他人が付けた名前")
      assert_equal new_user_response, response.parsed_body
      assert_equal "login", EmailAuthentication.last.purpose
      assert_nil users(:one).reload.display_name
      post "/api/v1/auth/verify", params: { token: token }, as: :json
      assert_response :ok
      assert_nil response.parsed_body["created_organization"]
      post "/api/v1/organization_invitations/#{link["code"]}/accept", as: :json
      assert_response :conflict
      assert_equal "new_users_only", response.parsed_body.dig("error", "code")
    end

    users(:one).update!(suspended_at: Time.current)
    reset!
    assert_no_difference -> { EmailAuthentication.count } do
      post "/api/v1/auth/create", params: { email: users(:one).email, invite_code: link["code"] }, as: :json
    end
    assert_response :ok
    assert_equal new_user_response, response.parsed_body
    assert_equal 0, OrganizationSignupLink.find(link["id"]).used_count
  end

  test "申し込みの後に別の方法で登録を終えた利用者には、テナントを作らない" do
    link = issue!
    reset!
    token = register!("late-member@example.com", link)
    user = User.create!(email: "late-member@example.com", password: SecureRandom.hex(16))
    user.organization_memberships.create!(organization: organizations(:one), role: :member, status: :active)
    assert_no_difference -> { Organization.count } do
      post "/api/v1/auth/verify", params: { token: token }, as: :json
    end
    assert_response :conflict
    assert_equal "new_users_only", response.parsed_body.dig("error", "code")
  end

  test "個別の招待の確認待ちだった新規利用者も使え、仮の組織には入らない" do
    invite = OrganizationInvite.create!(organization: organizations(:one), code: "pending-individual", expires_at: 1.day.from_now)
    Auth::MagicLinks.new.request_registration(email: "waiting@example.com", invite_code: invite.code, display_name: "User One 2")
    link = issue!
    reset!
    token = register!("waiting@example.com", link, display_name: "User One")
    post "/api/v1/auth/verify", params: { token: token }, as: :json
    assert_response :ok
    user = User.find_by!(email: "waiting@example.com")
    assert_equal [ "User Oneの組織" ], user.organizations.pluck(:name)
    assert_equal user.organizations.sole, user.organization
  end

  test "Discord のみのリンクでは、メールアドレスでの登録を API でも断る" do
    link = issue!(registration_method: "discord")
    assert_equal "discord", link["registration_method"]
    reset!
    get "/api/v1/organization_invitations/#{link["code"]}"
    assert_equal "discord", response.parsed_body.dig("invitation", "registration_method")
    # 認証方式を選ぶ前の確認では、リンクが使えることだけを答える。
    check!(link, nil)
    # 登録済みのアドレスでも同じ応答にし、アカウントの有無を示さない。
    [ "new-user@example.com", users(:one).email ].each do |email|
      assert_no_difference -> { EmailAuthentication.count } do
        post "/api/v1/auth/create", params: { email: email, invite_code: link["code"] }, as: :json
      end
      assert_response :unauthorized
      assert_equal "invitation_method_not_allowed", response.parsed_body.dig("error", "code")
    end
    post "/api/v1/auth/login", params: { email: users(:one).email }, as: :json
    assert_response :ok
    assert_equal "login", EmailAuthentication.where(email: users(:one).email).last.purpose
  end

  test "メールの確認を待つ間に Discord のみへ変わったら、確定の時点で断る" do
    link = issue!
    reset!
    token = register!("waiting-method@example.com", link)
    OrganizationSignupLink.find(link["id"]).update!(registration_method: "discord")
    assert_no_difference [ "User.count", "Organization.count" ] do
      post "/api/v1/auth/verify", params: { token: token }, as: :json
    end
    assert_equal "invitation_method_not_allowed", response.parsed_body.dig("error", "code")
    assert_equal 0, OrganizationSignupLink.find(link["id"]).used_count
  end

  test "登録方法は指定が無ければ両方で、発行後は API から変えられない" do
    link = issue!
    assert_equal "any", link["registration_method"]
    patch "#{PATH}/#{link["id"]}", params: { remaining_uses: 3, registration_method: "email", lock_version: link["lock_version"] }, as: :json
    assert_response :ok
    assert_equal [ 3, "any" ], data.values_at("remaining_uses", "registration_method")
  end

  test "メールの送り直しは前のリンクだけを無効にし、ほかの人の申し込みには影響しない" do
    link = issue!
    reset!
    first = register!("again@example.com", link)
    other = register!("other@example.com", link)
    second = register!("again@example.com", link)
    { first => :unauthorized, second => :ok, other => :ok }.each do |token, status|
      reset!
      post "/api/v1/auth/verify", params: { token: token }, as: :json
      assert_response status
    end
    assert_equal 2, OrganizationSignupLink.find(link["id"]).used_count
  end

  test "公開するメールと情報に、申し込んだ人の文字列と発行者の連絡先を載せない" do
    link = issue!
    reset!
    perform_enqueued_jobs { register!("target@example.com", link, display_name: "http://spam.example") }
    mail = ActionMailer::Base.deliveries.last
    [ mail.text_part, mail.html_part ].each do |part|
      assert_includes part.decoded, "登録すると、自分専用のドライブを利用できます。"
      assert_not_includes part.decoded, "組織"
      assert_not_includes part.decoded, "spam.example"
    end
    get "/api/v1/organization_invitations/#{link["code"]}"
    assert_response :ok
    assert_equal "self_service_signup", response.parsed_body.dig("invitation", "kind")
    assert_nil response.parsed_body.dig("invitation", "invited_by")
    assert_not_includes response.body, @admin.email
    assert_not_includes response.body, link["admin_name"]
  end

  test "申し込みで不正な入力を断る" do
    link = issue!
    reset!
    assert_no_difference -> { EmailAuthentication.count } do
      [ { email: "not-an-email" }, { email: "a@example.com", display_name: "改行\nあり" }, { email: "a@example.com", display_name: "あ" * 101 } ].each do |input|
        post "/api/v1/auth/create", params: { invite_code: link["code"], **input }, as: :json
        assert_response :bad_request
      end
    end
  end

  test "残り0回で止まり、同じ URL のまま回数を足すと再開する" do
    link = issue!(remaining_uses: 1)
    link = change!(link, 0)
    assert_equal [ "exhausted", nil ], link.values_at("status", "revoked_at")
    check!(link, "invitation_exhausted")
    link = change!(link, nil)
    assert_equal [ "active", nil ], link.values_at("status", "remaining_uses")
    check!(link, nil)
    link = change!(link, 3)
    assert_equal 3, link["remaining_uses"]
    logs = OperationLog.where(operation_type: "organization.signup_link_remaining_uses_changed").order(:id)
    assert_equal [ [ 1, 0 ], [ 0, nil ], [ nil, 3 ] ], logs.map { |log| log.change_set["remaining_uses"] }
    assert_equal [ @admin.id ], logs.map(&:actor_user_id).uniq
    assert_not_includes OperationLog.where(target_type: "OrganizationSignupLink").to_json, link["code"]

    assert_no_difference -> { OperationLog.where(operation_type: "organization.signup_link_remaining_uses_changed").count } do
      change!(link, 3)
    end
  end

  test "見ていない登録や変更があれば、残り回数の変更を断る" do
    link = issue!(remaining_uses: 5)
    change!(link, 4)
    patch "#{PATH}/#{link["id"]}", params: { remaining_uses: 6, lock_version: link["lock_version"] }, as: :json
    assert_response :conflict
    assert_equal "stale_signup_link", response.parsed_body.dig("error", "code")
    assert_equal 4, OrganizationSignupLink.find(link["id"]).remaining_uses
  end

  test "監査ログを残せなければ、残り回数も変えない" do
    link = issue!(remaining_uses: 5)
    original = OperationLogs::Recorder.method(:record!)
    OperationLogs::Recorder.define_singleton_method(:record!) { |**| nil }
    begin
      patch "#{PATH}/#{link["id"]}", params: { remaining_uses: 6, lock_version: link["lock_version"] }, as: :json
    ensure
      OperationLogs::Recorder.define_singleton_method(:record!, original)
    end
    assert_response :internal_server_error
    assert_equal 5, OrganizationSignupLink.find(link["id"]).remaining_uses
  end

  test "無効化は元に戻せず、作成済みのテナントには影響しない" do
    link = issue!
    reset!
    created = register!("kept@example.com", link)
    pending = register!("pending@example.com", link)
    post "/api/v1/auth/verify", params: { token: created }, as: :json
    assert_response :ok

    sign_in_with_magic_link(@admin)
    post "#{PATH}/#{link["id"]}/revoke", as: :json
    assert_response :ok
    assert_equal "revoked", data["status"]
    link = data
    post "#{PATH}/#{link["id"]}/revoke", as: :json
    assert_response :conflict
    patch "#{PATH}/#{link["id"]}", params: { remaining_uses: 5, lock_version: link["lock_version"] }, as: :json
    assert_response :conflict
    assert_equal "signup_link_revoked", response.parsed_body.dig("error", "code")

    check!(link, "invitation_revoked")
    post "/api/v1/auth/verify", params: { token: pending }, as: :json
    assert_response :unauthorized
    user = User.find_by!(email: "kept@example.com")
    assert user.active_membership_for(user.organization).organization_admin?
  end

  test "期限を過ぎると申し込めない" do
    link = issue!(expires_at: 40.days.from_now.iso8601)
    travel 41.days do
      check!(link, "invitation_expired")
    end
  end

  test "ポリシーは参照するので、発行後の変更が新しいテナントに適用され、使用中は削除できない" do
    link = issue!
    ai_usage_policies(:gemini).update!(storage_limit_bytes: 5)
    delete "/api/v1/system_admin/ai_usage_policies/#{ai_usage_policies(:gemini).id}"
    assert_response :unprocessable_content
    reset!
    post "/api/v1/auth/verify", params: { token: register!("policy@example.com", link) }, as: :json
    organization = Organization.find(response.parsed_body.dig("created_organization", "id"))
    assert_equal 5, DriveItems::StorageQuota.new(organization).usage[:storage_limit_bytes]
  end

  test "リンクごとの送信は60件に制限し、個人の制限を超えた申し込みは数えない" do
    link = issue!
    reset!
    controller = Api::V1::EmailAuthenticationsController
    assert_equal [ 60, 15.minutes ], [ controller::AUTH_REQUEST_SIGNUP_LINK_LIMIT, controller::AUTH_REQUEST_SIGNUP_LINK_PERIOD ]
    20.times { request_from("10.0.0.1", link) }
    assert_response :ok
    5.times { request_from("10.0.0.1", link) }
    assert_response :too_many_requests
    40.times { |index| request_from("10.0.1.#{index}", link) }
    assert_response :ok
    request_from("10.0.2.1", link)
    assert_response :too_many_requests
  end

  test "システム管理者以外の利用と不正な入力を拒む" do
    sign_in_with_magic_link(users(:one))
    get PATH
    assert_response :forbidden
    sign_in_with_magic_link(@admin)
    base = { admin_name: "a", ai_usage_policy_id: ai_usage_policies(:gemini).id, remaining_uses: 1 }
    [ base.merge(admin_name: " "), base.merge(admin_name: "あ" * 101), base.merge(ai_usage_policy_id: 0), base.merge(audio_only_uploads: "yes"),
      base.merge(registration_method: "password"), base.merge(registration_method: nil), base.except(:remaining_uses),
      base.merge(remaining_uses: 0), base.merge(remaining_uses: "3"), base.merge(remaining_uses: 2**31), base.merge(expires_at: 1.day.ago.iso8601),
      base.merge(expires_at: "x") ].each do |input|
      assert_no_difference -> { OrganizationSignupLink.count } do
        post PATH, params: input, as: :json
        assert_response :unprocessable_content, input.inspect
      end
    end
    link = issue!
    [ {}, { remaining_uses: -1, lock_version: 0 }, { lock_version: 0 }, { remaining_uses: 1 } ].each do |input|
      patch "#{PATH}/#{link["id"]}", params: input, as: :json
      assert_response :unprocessable_content, input.inspect
    end
  end

  private

  def data
    response.parsed_body.fetch("data")
  end

  def issue!(**options)
    sign_in_with_magic_link(@admin)
    post PATH, params: { admin_name: "社内向けの名称", ai_usage_policy_id: ai_usage_policies(:gemini).id, remaining_uses: nil, **options }, as: :json
    assert_response :created
    data
  end

  def change!(link, value)
    patch "#{PATH}/#{link["id"]}", params: { remaining_uses: value, lock_version: link["lock_version"] }, as: :json
    assert_response :ok
    data
  end

  def check!(link, code)
    post "/api/v1/auth/invitations/check", params: { invite_code: link["code"] }, as: :json
    code ? assert_equal(code, response.parsed_body.dig("error", "code")) : assert_response(:no_content)
  end

  # @return [String] メールに載せたトークン
  def register!(email, link, display_name: nil)
    post "/api/v1/auth/create", params: { email: email, invite_code: link["code"], display_name: display_name }, as: :json
    assert_response :ok
    EmailAuthentication.where(email: email).order(:id).last.delivery_token
  end

  def request_from(ip, link)
    post "/api/v1/auth/create", params: { email: "#{SecureRandom.hex(8)}@example.com", invite_code: link["code"] }, headers: { "REMOTE_ADDR" => ip }, as: :json
  end
end
