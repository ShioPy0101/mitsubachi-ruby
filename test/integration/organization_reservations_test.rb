require "test_helper"

class OrganizationReservationsTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    Rails.cache.clear
    @admin = users(:two)
    @admin.update!(role: :system_admin)
    @path = "/api/v1/system_admin/organization_reservations"
    @frontend_url = ENV["FRONTEND_URL"]
    ENV["FRONTEND_URL"] = "https://front.example"
  end

  teardown { ENV["FRONTEND_URL"] = @frontend_url }

  test "予約ではテナントを作らず、新規利用者のメール認証でポリシーと管理者権限を持つテナントを作る" do
    data = nil
    assert_no_difference -> { Organization.count } do
      data = reserve!(audio_only_uploads: true)
    end
    assert_equal [ "pending", nil, "unused" ], [ data["status"], data["organization"], data.dig("invite", "status") ]

    code = data.dig("invite", "code")
    sign_out :user
    post "/api/v1/auth/invitations/check", params: { invite_code: code }, as: :json
    assert_response :no_content
    get "/api/v1/organization_invitations/#{code}"
    invitation = response.parsed_body.fetch("invitation")
    assert_equal [ "tenant_creation", nil, "新しいテナント", "organization_admin" ],
      [ invitation["kind"], invitation.dig("organization", "id"), invitation.dig("organization", "name"), invitation["role"] ]

    assert_no_difference -> { Organization.count } do
      assert_emails 1 do
        perform_enqueued_jobs do
          post "/api/v1/auth/create", params: { email: "founder@example.com", invite_code: code, display_name: "管理者" }, as: :json
          assert_response :ok
        end
      end
    end
    mail = ActionMailer::Base.deliveries.last
    assert_includes mail.text_part.decoded, "「新しいテナント」"
    assert_not_includes mail.text_part.decoded, "社内向けの名称"
    token = mail.text_part.decoded[/token=([^&\s]+)/, 1]
    assert_difference -> { Organization.count } => 1, -> { OrganizationMembership.count } => 1 do
      post "/api/v1/auth/registration/verify", params: { token: token }, as: :json
      assert_response :ok
    end
    reservation = OrganizationReservation.find(data["id"])
    organization = reservation.organization
    user = User.find_by!(email: "founder@example.com")
    assert_equal [ "新しいテナント", ai_usage_policies(:gemini), true ], [ organization.name, organization.ai_usage_policy, organization.audio_only_uploads ]
    assert user.active_membership_for(organization).organization_admin?
    assert_equal organization, user.organization
    assert_equal [ "completed", "used", user ], [ reservation.status, reservation.organization_invites.sole.status, reservation.organization_invites.sole.used_by_user ]
    assert_equal reservation.id, OperationLog.find_by!(operation_type: "organization.created", organization: organization).metadata["organization_reservation_id"]

    post "/api/v1/auth/registration/verify", params: { token: token }, as: :json
    assert_response :unauthorized
    post "/api/v1/auth/create", params: { email: "other@example.com", invite_code: code }, as: :json
    assert_response :unauthorized
    assert_equal 1, Organization.where(name: "新しいテナント").count
  end

  test "組織名の指定が無ければ表示名から決め、作成した組織を認証の応答で返す" do
    code = reserve!(organization_name: " ").dig("invite", "code")
    reset!
    get "/api/v1/organization_invitations/#{code}"
    assert_nil response.parsed_body.dig("invitation", "organization", "name")

    perform_enqueued_jobs do
      post "/api/v1/auth/create", params: { email: "maru@example.com", invite_code: code, display_name: "丸山" }, as: :json
      assert_response :ok
    end
    mail = ActionMailer::Base.deliveries.last
    [ mail.text_part, mail.html_part ].each { |part| assert_includes part.decoded, "組織「丸山の組織」が作成されます" }
    post "/api/v1/auth/verify", params: { token: mail.text_part.decoded[/token=([^&\s]+)/, 1] }, as: :json
    assert_response :ok
    organization = User.find_by!(email: "maru@example.com").organization
    assert_equal({ "id" => organization.id, "name" => "丸山の組織" }, response.parsed_body["created_organization"])
  end

  test "ログイン済みの利用者には、作成される組織名を承諾の前に示す" do
    users(:one).update!(display_name: "既存の利用者")
    data = reserve!(organization_name: nil)
    sign_in_with_magic_link(users(:one))
    assert_nil response.parsed_body["created_organization"]
    path = "/api/v1/organization_invitations/#{data.dig("invite", "code")}"
    get path
    assert_equal "既存の利用者の組織", response.parsed_body.dig("invitation", "organization", "name")
    assert_difference -> { Organization.count }, 1 do
      2.times { post "#{path}/accept", as: :json }
    end
    assert_response :conflict
    # 応答を失っても、読み直せば作成した組織が分かる。
    get path
    assert_equal OrganizationReservation.find(data["id"]).organization_id, response.parsed_body.dig("invitation", "organization", "id")
    assert response.parsed_body.dig("invitation", "accepted_at")
  end

  test "表示名が無い利用者の組織にも名前を付ける" do
    assert_equal "新しい組織", OrganizationReservation.new.tenant_name(User.new)
  end

  test "予約の後のポリシーの変更は、作成するテナントに適用される" do
    data = reserve!
    ai_usage_policies(:gemini).update!(storage_limit_bytes: 5)
    accept!(data)
    assert_response :ok
    organization = OrganizationReservation.find(data["id"]).organization
    assert_equal 5, DriveItems::StorageQuota.new(organization).usage[:storage_limit_bytes]
    delete "/api/v1/system_admin/ai_usage_policies/#{ai_usage_policies(:gemini).id}"
    assert_response :forbidden
  end

  test "ログイン済みの利用者も承諾でき、既存の所属と旧来の組織を変えない" do
    data = reserve!
    accept!(data)
    assert_response :ok
    user = users(:one)
    membership = response.parsed_body.fetch("membership")
    assert_equal [ "新しいテナント", "organization_admin" ], [ membership.dig("organization", "name"), membership["role"] ]
    assert_equal organizations(:one), user.reload.organization
    assert user.active_membership_for(organizations(:one))
    accept!(data)
    assert_response :conflict
  end

  test "メール認証の期限が切れても、組織は残らず招待コードを使い直せる" do
    code = reserve!.dig("invite", "code")
    sign_out :user
    assert_no_difference -> { Organization.count } do
      registration = Auth::MagicLinks.new.request_registration(email: "late@example.com", invite_code: code, display_name: "同じ名前")
      travel 16.minutes do
        assert_raises(Auth::MagicLinks::Failure) { Auth::MagicLinks.new.verify(registration.token, expected_purpose: "registration") }
        # 登録途中の利用者どうしの表示名は重複とみなさない。
        assert Auth::MagicLinks.new.request_registration(email: "retry@example.com", invite_code: code, display_name: "同じ名前").token
      end
    end
  end

  test "メールアドレスを誤入力しても、同じ招待コードですぐに入力し直して組織を作れる" do
    data = reserve!(organization_name: nil)
    code = data.dig("invite", "code")
    reset!
    tokens = assert_no_difference -> { Organization.count } do
      %w[typo-founder@example.com founder@example.com].map do |email|
        post "/api/v1/auth/create", params: { email: email, invite_code: code, display_name: "丸山" }, as: :json
        assert_response :ok
        assert_nil OrganizationInvite.find_by!(code: code).used_at
        EmailAuthentication.where(email: email).sole.delivery_token
      end
    end
    assert_no_difference -> { Organization.count } do
      post "/api/v1/auth/registration/verify", params: { token: tokens.first }, as: :json
      assert_response :unauthorized
    end
    assert_difference -> { Organization.count }, 1 do
      post "/api/v1/auth/registration/verify", params: { token: tokens.last }, as: :json
      assert_response :ok
    end
    reservation = OrganizationReservation.find(data["id"])
    user = User.find_by!(email: "founder@example.com")
    assert_equal [ "丸山の組織", user, "completed" ],
      [ reservation.organization.name, reservation.organization_invites.sole.used_by_user, reservation.status ]
    assert user.active_membership_for(reservation.organization).organization_admin?
    assert_empty User.find_by!(email: "typo-founder@example.com").organization_memberships
  end

  test "招待コードを再発行したら、確認待ちだったメールアドレスでもすぐに申し込める" do
    data = reserve!
    Auth::MagicLinks.new.request_registration(email: "founder@example.com", invite_code: data.dig("invite", "code"))
    post "#{@path}/#{data["id"]}/invites", as: :json
    assert_response :created
    code = response.parsed_body.dig("data", "invite", "code")
    assert Auth::MagicLinks.new.request_registration(email: "founder@example.com", invite_code: code).token
  end

  test "取り消しと再発行で前の招待コードを使えなくする" do
    data = reserve!
    first = data.dig("invite", "code")
    post "#{@path}/#{data["id"]}/invites", params: { expires_at: 2.days.from_now.iso8601 }, as: :json
    assert_response :created
    second = response.parsed_body.dig("data", "invite", "code")
    assert_not_equal first, second
    assert OrganizationInvite.find_by!(code: first).revoked?

    post "#{@path}/#{data["id"]}/cancel", as: :json
    assert_response :ok
    assert_equal [ "cancelled", "revoked" ], [ response.parsed_body.dig("data", "status"), response.parsed_body.dig("data", "invite", "status") ]
    post "#{@path}/#{data["id"]}/invites", as: :json
    assert_response :conflict
    assert_no_difference -> { Organization.count } do
      accept!({ "invite" => { "code" => second } })
      assert_response :gone
    end
    sign_in_with_magic_link(@admin)
    get @path, params: { status: "cancelled" }
    assert_equal [ data["id"] ], response.parsed_body.fetch("data").pluck("id")
    get @path, params: { status: "pending" }
    assert_empty response.parsed_body.fetch("data")
    get "/api/v1/admin/organizations", params: { q: "新しいテナント" }
    assert_empty response.parsed_body.fetch("data")
  end

  test "システム管理者以外の利用と不正な入力を拒む" do
    sign_in_with_magic_link(users(:one))
    get @path
    assert_response :forbidden
    sign_in_with_magic_link(@admin)
    base = { admin_name: "a", organization_name: "b", ai_usage_policy_id: ai_usage_policies(:gemini).id }
    [ base.merge(admin_name: " "), base.merge(organization_name: "あ" * 101), base.merge(ai_usage_policy_id: 0), base.merge(audio_only_uploads: "yes"),
      base.merge(expires_at: 1.day.ago.iso8601), base.merge(expires_at: 60.days.from_now.iso8601), base.merge(expires_at: "x") ].each do |input|
      assert_no_difference [ "OrganizationReservation.count", "OrganizationInvite.count" ] do
        post @path, params: input, as: :json
        assert_response :unprocessable_content, input.inspect
      end
    end
  end

  test "招待の参加先は組織か予約のどちらか1つ" do
    reservation = OrganizationReservation.find(reserve!["id"])
    attributes = { code: SecureRandom.hex, expires_at: 1.day.from_now }
    assert_not OrganizationInvite.new(attributes).valid?
    assert_not OrganizationInvite.new(**attributes, organization: organizations(:one), organization_reservation: reservation).valid?
    assert_raises(ActiveRecord::CheckViolation) do
      OrganizationInvite.transaction(requires_new: true) { reservation.organization_invites.sole.update_columns(organization_id: organizations(:one).id) }
    end
  end

  private

  def reserve!(**options)
    sign_in_with_magic_link(@admin)
    post @path, params: { admin_name: "社内向けの名称", organization_name: "新しいテナント", ai_usage_policy_id: ai_usage_policies(:gemini).id, **options }, as: :json
    assert_response :created
    response.parsed_body.fetch("data")
  end

  def accept!(data)
    sign_in_with_magic_link(users(:one))
    post "/api/v1/organization_invitations/#{data.dig("invite", "code")}/accept", as: :json
  end
end
