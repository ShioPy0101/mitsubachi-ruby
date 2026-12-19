require "test_helper"

class EmailAuthenticationsControllerTest < ActionDispatch::IntegrationTest
  include ActiveJob::TestHelper

  setup do
    Rails.cache.clear
  end

  def assert_auth_error(message, code:)
    error = response.parsed_body.fetch("error")
    assert_equal code.to_s, error.fetch("code")
    assert_equal message, error.fetch("message")
  end

  def assert_generic_login_response
    assert_response :ok
    assert_equal(
      { "message" => Api::V1::EmailAuthenticationsController::LOGIN_REQUEST_MESSAGE },
      response.parsed_body
    )
  end

  test "should require params for create" do
    post api_v1_auth_create_url
    assert_response :bad_request
  end

  test "invite checks report validation errors without consuming or reserving the invite" do
    invite = OrganizationInvite.create!(organization: organizations(:one), code: "precheck-fixture", expires_at: 1.day.from_now)
    assert_no_difference [ "EmailAuthentication.count", "OrganizationMembership.count", "User.count" ] do
      2.times do
        post "/api/v1/auth/invitations/check", params: { invite_code: invite.code }, as: :json
        assert_response :no_content
      end
    end
    assert_nil invite.reload.used_at
    assert_nil invite.stand_by_at
    invite.update!(expires_at: 1.minute.ago)
    post "/api/v1/auth/invitations/check", params: { invite_code: invite.code }, as: :json
    assert_auth_error "招待リンクの有効期限が切れています", code: :invitation_expired
    invite.update!(used_at: Time.current)
    post "/api/v1/auth/invitations/check", params: { invite_code: invite.code }, as: :json
    assert_auth_error "この招待コードは既に使用されています", code: :invitation_consumed
    post "/api/v1/auth/invitations/check", params: { invite_code: "unknown-fixture" }, as: :json
    assert_auth_error "招待コードが正しくありません", code: :invalid_invitation
  end

  test "registration leaves a revoked or email-restricted invite unused" do
    invite = OrganizationInvite.create!(organization: organizations(:one), code: "email-fixture",
      email: "invited@example.com", expires_at: 1.day.from_now)
    assert_no_difference "EmailAuthentication.count" do
      post api_v1_auth_create_url, params: { email: "other@example.com", invite_code: invite.code }
      assert_auth_error "招待されたメールアドレスを入力してください", code: :invitation_email_mismatch
      invite.update!(revoked_at: Time.current)
      post api_v1_auth_create_url, params: { email: invite.email, invite_code: invite.code }
      assert_auth_error "この招待は取り消されています", code: :invitation_revoked
    end
    assert_nil invite.reload.used_at
    assert_nil invite.stand_by_at
  end

  test "should require params for verify" do
    post api_v1_auth_verify_url
    assert_response :bad_request
  end

  test "auth requests are rate limited by email" do
    5.times do
      post api_v1_auth_login_url, params: { email: "limited@example.com" }
    end

    post api_v1_auth_login_url, params: { email: "limited@example.com" }

    assert_response :too_many_requests
    assert_equal "900", response.headers["Retry-After"]
    assert_equal(
      { "error" => "リクエスト数が上限を超えました。しばらく待ってから再試行してください" },
      response.parsed_body
    )
  end

  test "login does not disclose provisional invite user state" do
    user = User.create!(
      organization: organizations(:one),
      email: "pending@example.com",
      password: "password123"
    )
    invite = OrganizationInvite.create!(
      organization: organizations(:one),
      code: "pending-invite",
      expires_at: 1.day.from_now,
      stand_by_user: user,
      stand_by_at: 1.minute.ago
    )
    EmailAuthentication.create!(
      email: email_for(user),
      token: Digest::SHA256.hexdigest("pending-registration-token"),
      expires_at: 15.minutes.from_now,
      purpose: "registration",
      organization_invite: invite
    )

    assert_difference "OperationLog.where(operation_type: 'auth.login_link_requested', result: 'failure').count", 1 do
      assert_no_difference "EmailAuthentication.count" do
        post api_v1_auth_login_url, params: { email: "pending@example.com" }
      end
    end

    assert_generic_login_response
  end

  test "login accepts verified user with multiple memberships and stale registration standby" do
    user = User.create!(
      organization: organizations(:one),
      email: "multi-verified@example.com",
      password: "password123"
    )
    user.organization_memberships.create!(
      organization: organizations(:one),
      role: :organization_admin,
      status: :active
    )
    user.organization_memberships.create!(
      organization: organizations(:two),
      role: :member,
      status: :active
    )
    OrganizationInvite.create!(
      organization: organizations(:two),
      code: "stale-registration-after-verified",
      expires_at: 1.day.from_now,
      stand_by_user: user,
      stand_by_at: 20.minutes.ago
    )

    assert_difference "EmailAuthentication.count", 1 do
      post api_v1_auth_login_url, params: { email: email_for(user) }
    end

    assert_response :ok
  end

  test "magic link login continues while the encryption key is unavailable" do
    user = users(:one)
    with_env("EMAIL_ENCRYPTION_KEY" => nil) do
      assert_difference "EmailAuthentication.count", 1 do
        post api_v1_auth_login_url, params: { email: email_for(user) }
      end
      assert_generic_login_response

      sign_in_with_magic_link(user)
      assert_equal user.id, response.parsed_body.dig("user", "id")
      assert_nil response.parsed_body.dig("user", "email")

      get api_v1_me_url
      assert_response :ok
    end

    sign_in_with_magic_link(user)
    assert_equal "test1@example.com", response.parsed_body.dig("user", "email")
  end

  test "login accepts active membership when legacy organization id is nil" do
    user = User.create!(
      organization: organizations(:one),
      email: "membership-without-legacy-org@example.com",
      password: "password123"
    )
    user.organization_memberships.create!(
      organization: organizations(:one),
      role: :member,
      status: :active
    )
    user.update_column(:organization_id, nil)

    assert_difference "EmailAuthentication.count", 1 do
      post api_v1_auth_login_url, params: { email: email_for(user) }
    end

    assert_response :ok
  end

  test "login accepts verified user after registration standby window" do
    user = User.create!(
      organization: organizations(:one),
      email: "verified-after-window@example.com",
      password: "password123"
    )
    user.organization_memberships.create!(
      organization: organizations(:one),
      role: :member,
      status: :active
    )
    invite = OrganizationInvite.create!(
      organization: organizations(:one),
      code: "used-registration-before-window",
      expires_at: 1.day.from_now,
      used_at: 20.minutes.ago,
      used_by_user: user
    )
    EmailAuthentication.create!(
      email: email_for(user),
      token: Digest::SHA256.hexdigest("used-registration-token-before-window"),
      expires_at: 1.minute.ago,
      purpose: "registration",
      used_at: 20.minutes.ago,
      organization_invite: invite
    )

    assert_difference "EmailAuthentication.count", 1 do
      post api_v1_auth_login_url, params: { email: email_for(user) }
    end

    assert_response :ok
  end

  test "login does not disclose missing active organization membership" do
    user = User.create!(
      organization: organizations(:one),
      email: "no-membership@example.com",
      password: "password123"
    )

    assert_no_difference "EmailAuthentication.count" do
      post api_v1_auth_login_url, params: { email: email_for(user) }
    end

    assert_generic_login_response
  end

  test "create rejects expired invite with dedicated invitation error" do
    invite = OrganizationInvite.create!(
      organization: organizations(:one),
      code: "expired-registration-invite",
      expires_at: 1.minute.ago
    )

    assert_no_difference "EmailAuthentication.count" do
      post api_v1_auth_create_url, params: {
        email: "expired-invite@example.com",
        invite_code: invite.code
      }
    end

    assert_response :unauthorized
    assert_auth_error "招待リンクの有効期限が切れています", code: :invitation_expired
  end

  test "login does not disclose suspended user state" do
    user = User.create!(
      organization: organizations(:one),
      email: "suspended-login@example.com",
      password: "password123",
      suspended_at: Time.current
    )

    assert_no_difference "EmailAuthentication.count" do
      post api_v1_auth_login_url, params: { email: email_for(user) }
    end

    assert_generic_login_response
  end

  test "login does not disclose whether an email is registered" do
    assert_difference "OperationLog.where(operation_type: 'auth.login_link_requested', result: 'failure').count", 1 do
      assert_no_difference "EmailAuthentication.count" do
        post api_v1_auth_login_url, params: { email: "unknown@example.com" }
      end
    end

    assert_generic_login_response
  end

  test "create reuses stale provisional user" do
    user = User.create!(
      organization: organizations(:one),
      email: "stale@example.com",
      password: "password123"
    )
    stale_invite = OrganizationInvite.create!(
      organization: organizations(:one),
      code: "stale-invite",
      expires_at: 1.day.from_now,
      stand_by_user: user,
      stand_by_at: 20.minutes.ago
    )
    invite = OrganizationInvite.create!(
      organization: organizations(:two),
      code: "fresh-invite",
      expires_at: 1.day.from_now
    )

    assert_difference "EmailAuthentication.count", 1 do
      assert_difference "OperationLog.where(operation_type: 'auth.registration_link_requested').count", 1 do
        post api_v1_auth_create_url, params: {
          email: " stale@example.com ",
          invite_code: "fresh-invite"
        }
      end
    end

    assert_response :ok
    assert_equal organizations(:one), user.reload.organization
    assert_nil stale_invite.reload.stand_by_user
    assert_equal user, invite.reload.stand_by_user
    assert invite.stand_by_at.present?
  end

  test "create invites registered user to another organization without moving current organization" do
    user = User.create!(
      organization: organizations(:one),
      email: "registered@example.com",
      password: "password123"
    )
    user.organization_memberships.create!(
      organization: organizations(:one),
      role: :member,
      status: :active
    )
    invite = OrganizationInvite.create!(
      organization: organizations(:two),
      code: "other-org-invite",
      expires_at: 1.day.from_now
    )

    assert_difference "EmailAuthentication.count", 1 do
      post api_v1_auth_create_url, params: {
        email: "registered@example.com",
        invite_code: invite.code
      }
    end

    assert_response :ok
    assert_equal organizations(:one), user.reload.organization
    assert_equal user, invite.reload.stand_by_user
  end

  test "verify registration adds membership without changing other organization memberships" do
    user = User.create!(
      organization: organizations(:one),
      email: "join-other@example.com",
      password: "password123"
    )
    user.organization_memberships.create!(
      organization: organizations(:one),
      role: :organization_admin,
      status: :active
    )
    invite = OrganizationInvite.create!(
      organization: organizations(:two),
      code: "join-other-invite",
      email: "join-other@example.com",
      expires_at: 1.day.from_now,
      stand_by_user: user,
      stand_by_at: Time.current
    )
    raw_token = "join-other-token"
    EmailAuthentication.create!(
      email: email_for(user),
      token: Digest::SHA256.hexdigest(raw_token),
      expires_at: 15.minutes.from_now,
      purpose: "registration",
      delivery_token: raw_token,
      organization_invite: invite
    )

    assert_difference "user.organization_memberships.count", 1 do
      post api_v1_auth_registration_verify_url, params: { token: raw_token }
    end

    assert_response :ok
    assert user.active_membership_for(organizations(:one)).organization_admin?
    assert user.active_membership_for(organizations(:two)).member?
    assert_equal organizations(:one), user.reload.organization
  end

  test "create rolls back stand-by state when authentication creation fails" do
    invite = OrganizationInvite.create!(
      organization: organizations(:one),
      code: "rollback-invite",
      expires_at: 1.day.from_now
    )
    original_create = EmailAuthentication.method(:create!)

    EmailAuthentication.define_singleton_method(:create!) do |*|
      raise ActiveRecord::RecordInvalid.new(EmailAuthentication.new)
    end

    assert_no_difference "User.count" do
      post api_v1_auth_create_url, params: {
        email: "rollback@example.com",
        invite_code: invite.code
      }
    end

    assert_response :unprocessable_entity
  ensure
    EmailAuthentication.define_singleton_method(:create!, original_create)
    assert_nil invite.reload.stand_by_user
    assert_nil invite.stand_by_at
  end

  test "same active invite cannot create multiple stand-by requests" do
    invite = OrganizationInvite.create!(
      organization: organizations(:one),
      code: "single-standby-invite",
      expires_at: 1.day.from_now
    )

    assert_difference "EmailAuthentication.count", 1 do
      post api_v1_auth_create_url, params: {
        email: "first-standby@example.com",
        invite_code: invite.code
      }
    end
    assert_response :ok

    assert_no_difference "EmailAuthentication.count" do
      post api_v1_auth_create_url, params: {
        email: "second-standby@example.com",
        invite_code: invite.code
      }
    end
    assert_response :conflict
  end

  test "login expires previous active login tokens for same email" do
    user = User.create!(
      organization: organizations(:one),
      email: "repeat-login@example.com",
      password: "password123"
    )
    user.organization_memberships.create!(
      organization: organizations(:one),
      role: :member,
      status: :active
    )
    old_authentication = EmailAuthentication.create!(
      email: email_for(user),
      token: Digest::SHA256.hexdigest("old-login-token"),
      expires_at: 15.minutes.from_now
    )

    assert_difference "EmailAuthentication.count", 1 do
      post api_v1_auth_login_url, params: { email: " REPEAT-LOGIN@example.com " }
    end

    assert_response :ok
    assert old_authentication.reload.used_at.present?
  end

  test "verify invite magic link marks invite and authentication used" do
    user = User.create!(
      organization: organizations(:one),
      email: "verified@example.com",
      password: "password123"
    )
    invite = OrganizationInvite.create!(
      organization: organizations(:one),
      code: "verify-invite",
      expires_at: 1.day.from_now,
      stand_by_user: user,
      stand_by_at: 1.minute.ago
    )
    raw_token = "verify-token"
    authentication = EmailAuthentication.create!(
      email: "verified@example.com",
      token: Digest::SHA256.hexdigest(raw_token),
      expires_at: 15.minutes.from_now,
      purpose: "registration",
      organization_invite: invite
    )

    post api_v1_auth_verify_url, params: { token: raw_token }

    assert_response :ok
    assert authentication.reload.used_at.present?
    assert invite.reload.used_at.present?
    assert_equal user, invite.used_by_user
    assert_nil invite.stand_by_user
    assert_nil invite.stand_by_at
  end

  test "verify login magic link works with normalized email lookup" do
    user = User.create!(
      organization: organizations(:one),
      email: "mixedcase@example.com",
      password: "password123"
    )
    user.organization_memberships.create!(
      organization: organizations(:one),
      role: :member,
      status: :active
    )
    raw_token = "login-token"
    authentication = EmailAuthentication.create!(
      email: " MixedCase@Example.com ",
      token: Digest::SHA256.hexdigest(raw_token),
      expires_at: 15.minutes.from_now
    )

    post api_v1_auth_verify_url, params: { token: raw_token }

    assert_response :ok
    assert authentication.reload.used_at.present?
    assert_equal user.id, response.parsed_body.dig("user", "id")
  end

  test "verify login accepts active membership when legacy organization id is nil" do
    user = User.create!(
      organization: organizations(:one),
      email: "verify-without-legacy-org@example.com",
      password: "password123"
    )
    user.organization_memberships.create!(
      organization: organizations(:one),
      role: :member,
      status: :active
    )
    user.update_column(:organization_id, nil)
    raw_token = "login-token-without-legacy-org"
    authentication = EmailAuthentication.create!(
      email: email_for(user),
      token: Digest::SHA256.hexdigest(raw_token),
      expires_at: 15.minutes.from_now
    )

    assert_difference "OperationLog.where(operation_type: 'auth.login_succeeded', organization: organizations(:one)).count", 1 do
      post api_v1_auth_login_verify_url, params: { token: raw_token }
    end

    assert_response :ok
    assert authentication.reload.used_at.present?
    assert_equal user.id, response.parsed_body.dig("user", "id")
  end

  test "verify rejects used token" do
    raw_token = "used-token"
    EmailAuthentication.create!(
      email: email_for(users(:one)),
      token: Digest::SHA256.hexdigest(raw_token),
      expires_at: 15.minutes.from_now,
      used_at: Time.current
    )

    post api_v1_auth_verify_url, params: { token: raw_token }

    assert_response :unauthorized
    assert_auth_error "このリンクは既に使用されています", code: :authentication_failed
  end

  test "verify rejects expired token without marking used" do
    raw_token = "expired-token"
    authentication = EmailAuthentication.create!(
      email: email_for(users(:one)),
      token: Digest::SHA256.hexdigest(raw_token),
      expires_at: 1.second.ago
    )

    post api_v1_auth_verify_url, params: { token: raw_token }

    assert_response :unauthorized
    assert_auth_error "リンクの有効期限が切れています", code: :authentication_failed
    assert_nil authentication.reload.used_at
  end

  test "login link issued before suspension cannot be verified and is consumed" do
    user = User.create!(
      organization: organizations(:one),
      email: "suspend-after-link@example.com",
      password: "password123"
    )
    raw_token = "pre-suspend-token"
    authentication = EmailAuthentication.create!(
      email: email_for(user),
      token: Digest::SHA256.hexdigest(raw_token),
      expires_at: 15.minutes.from_now
    )
    user.update!(suspended_at: Time.current)

    post api_v1_auth_verify_url, params: { token: raw_token }

    assert_response :unauthorized
    assert_auth_error "このユーザーは停止されています", code: :authentication_failed
    assert authentication.reload.used_at.present?
  end

  test "registration link cannot be verified after stand-by user is suspended and is consumed" do
    user = User.create!(
      organization: organizations(:one),
      email: "suspended-standby@example.com",
      password: "password123",
      suspended_at: Time.current
    )
    invite = OrganizationInvite.create!(
      organization: organizations(:one),
      code: "suspended-standby-invite",
      expires_at: 1.day.from_now,
      stand_by_user: user,
      stand_by_at: 1.minute.ago
    )
    raw_token = "suspended-registration-token"
    authentication = EmailAuthentication.create!(
      email: email_for(user),
      token: Digest::SHA256.hexdigest(raw_token),
      expires_at: 15.minutes.from_now,
      purpose: "registration",
      organization_invite: invite
    )

    post api_v1_auth_verify_url, params: { token: raw_token }

    assert_response :unauthorized
    assert_auth_error "このユーザーは停止されています", code: :authentication_failed
    assert authentication.reload.used_at.present?
    assert_nil invite.reload.used_at
  end

  test "same token cannot be verified twice" do
    raw_token = "single-use-token"
    authentication = EmailAuthentication.create!(
      email: email_for(users(:one)),
      token: Digest::SHA256.hexdigest(raw_token),
      expires_at: 15.minutes.from_now
    )

    post api_v1_auth_verify_url, params: { token: raw_token }
    assert_response :ok
    assert authentication.reload.used_at.present?

    post api_v1_auth_verify_url, params: { token: raw_token }
    assert_response :unauthorized
    assert_auth_error "このリンクは既に使用されています", code: :authentication_failed
  end

  test "registration verify fails without using invite when stand-by user mismatches" do
    correct_user = User.create!(
      organization: organizations(:one),
      email: "correct-standby@example.com",
      password: "password123"
    )
    wrong_user = User.create!(
      organization: organizations(:one),
      email: "wrong-standby@example.com",
      password: "password123"
    )
    invite = OrganizationInvite.create!(
      organization: organizations(:one),
      code: "mismatch-invite",
      expires_at: 1.day.from_now,
      stand_by_user: wrong_user,
      stand_by_at: 1.minute.ago
    )
    raw_token = "mismatch-token"
    authentication = EmailAuthentication.create!(
      email: email_for(correct_user),
      token: Digest::SHA256.hexdigest(raw_token),
      expires_at: 15.minutes.from_now,
      purpose: "registration",
      organization_invite: invite
    )

    post api_v1_auth_verify_url, params: { token: raw_token }

    assert_response :unauthorized
    assert_nil invite.reload.used_at
    assert_nil authentication.reload.used_at
  end

  test "registration verify endpoint rejects login token" do
    raw_token = "login-token-on-registration-endpoint"
    EmailAuthentication.create!(
      email: email_for(users(:one)),
      token: Digest::SHA256.hexdigest(raw_token),
      expires_at: 15.minutes.from_now,
      purpose: "login"
    )

    post api_v1_auth_registration_verify_url, params: { token: raw_token }

    assert_response :unauthorized
    assert_auth_error "リンクの用途が正しくありません", code: :authentication_failed
  end

  test "login verify endpoint rejects registration token" do
    user = User.create!(
      organization: organizations(:one),
      email: "registration-on-login-endpoint@example.com",
      password: "password123"
    )
    invite = OrganizationInvite.create!(
      organization: organizations(:one),
      code: "registration-on-login-endpoint",
      expires_at: 1.day.from_now,
      stand_by_user: user,
      stand_by_at: 1.minute.ago
    )
    raw_token = "registration-token-on-login-endpoint"
    EmailAuthentication.create!(
      email: email_for(user),
      token: Digest::SHA256.hexdigest(raw_token),
      expires_at: 15.minutes.from_now,
      purpose: "registration",
      organization_invite: invite
    )

    post api_v1_auth_login_verify_url, params: { token: raw_token }

    assert_response :unauthorized
    assert_auth_error "リンクの用途が正しくありません", code: :authentication_failed
  end
end
