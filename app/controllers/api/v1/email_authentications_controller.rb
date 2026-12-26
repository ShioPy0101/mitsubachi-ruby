class Api::V1::EmailAuthenticationsController < ApplicationController
  AUTH_REQUEST_IP_LIMIT = 20
  AUTH_REQUEST_IP_PERIOD = 10.minutes
  AUTH_REQUEST_EMAIL_LIMIT = 5
  AUTH_REQUEST_EMAIL_PERIOD = 15.minutes
  # 1つの招待コードから何度でも送り直せるので、多数の宛先への大量送信に使われないよう招待ごとにも制限する。
  AUTH_REQUEST_INVITE_LIMIT = 10
  AUTH_REQUEST_INVITE_PERIOD = 15.minutes
  # 公開して多数の人に配る招待リンクは、個別の招待コードとは別の枠で、リンクごとに制限する。
  AUTH_REQUEST_SIGNUP_LINK_LIMIT = 60
  AUTH_REQUEST_SIGNUP_LINK_PERIOD = 15.minutes
  VERIFY_REQUEST_IP_LIMIT = 60
  VERIFY_REQUEST_IP_PERIOD = 10.minutes
  LOGIN_REQUEST_MESSAGE = "登録済みの場合は認証リンクを送信しました".freeze

  before_action :rate_limit_auth_request!, only: %i[create login]
  before_action :rate_limit_verify_request!, only: %i[verify verify_registration verify_login check_invite]

  def check_invite
    response.headers["Cache-Control"] = "private, no-store"
    auth_magic_links.check_registration_invite!(params[:invite_code])
    head :no_content
  rescue Auth::MagicLinks::Failure => error
    render_error(error)
  end

  def create
    result = auth_magic_links.request_registration(
      email: params[:email],
      invite_code: params[:invite_code],
      display_name: params[:display_name]
    )
    # 公開の招待リンクに登録済みのアドレスが入力されると、ログイン用のリンクか、送るものが無い（nil）結果になる。
    # 応答は登録の案内と変えない。
    deliver_magic_link(result) if result
    record_operation!(
      operation_type: "auth.registration_link_requested",
      actor_user: result&.user,
      organization: result&.organization,
      target: result&.organization_invite || signup_link,
      metadata: { email_identifier: OperationLogs::EmailIdentifier.call(normalize_email(params[:email])), sent_link: result&.authentication&.purpose }
    )

    render json: { message: "認証リンクを送信しました" }, status: :ok
  rescue Auth::MagicLinks::Failure => error
    record_auth_failure!("auth.registration_link_requested", email: normalize_email(params[:email]), error: error)
    render_error(error)
  end

  def login
    result = auth_magic_links.request_login(email: params[:email])
    deliver_magic_link(result)
    record_operation!(
      operation_type: "auth.login_link_requested",
      actor_user: result.user,
      organization: result.organization,
      target: result.user,
      metadata: { email_identifier: OperationLogs::EmailIdentifier.call(result.email) }
    )

    render_login_request_response
  rescue Auth::MagicLinks::Failure => error
    record_auth_failure!("auth.login_link_requested", email: normalize_email(params[:email]), error: error)
    # 公開されたログイン入口でaccountの存在・停止・membership状態を応答差から列挙させない。
    # 詳細な失敗理由は監査ログにだけ残し、入力欠落以外は成功時と同じ応答へ揃える。
    error.status == :bad_request ? render_error(error) : render_login_request_response
  end

  def verify
    render_verified_user(auth_magic_links.verify(params[:token]))
  rescue Auth::MagicLinks::Failure => error
    record_auth_failure!("auth.verification_failed", error: error)
    render_error(error)
  end

  def verify_registration
    verify_for_purpose!("registration")
  end

  def verify_login
    verify_for_purpose!("login")
  end

  private

  def verify_for_purpose!(purpose)
    render_verified_user(auth_magic_links.verify(params[:token], expected_purpose: purpose))
  rescue Auth::MagicLinks::Failure => error
    record_auth_failure!("auth.#{purpose}_verification_failed", error: error)
    render_error(error)
  end

  def deliver_magic_link(result)
    EmailAuthentications::MagicLinkDelivery.call(
      email: result.email,
      organization: result.organization,
      organizations: result.organizations,
      authentication: result.authentication,
      organization_name: result.destination_name,
      creates_organization: result.creates_organization?
    )
  end

  def render_verified_user(result)
    create_authenticated_session!(result.user)
    record_tenant_created!(result.reservation, result.user) if result.reservation
    record_operation!(
      operation_type: result.purpose == "login" ? "auth.login_succeeded" : "auth.registration_verified",
      actor_user: result.user,
      organization: result.reservation&.organization || result.organization_invite&.destination_organization || login_organization_for(result.user),
      target: result.user
    )

    render json: {
      message: "ログインに成功しました",
      user: {
        id: result.user.id,
        email: result.user.email,
        display_name: result.user.display_name
      },
      # 複数の組織に所属する利用者でも、作成した組織を選んだ状態で始められるようにする。
      created_organization: result.reservation&.organization&.slice(:id, :name)
    }, status: :ok
  end

  def record_tenant_created!(reservation, user)
    organization = reservation.organization
    record_operation!(operation_type: "organization.created", actor_user: user, organization: organization, target: organization,
      changes: { name: [ nil, organization.name ] },
      metadata: { organization_reservation_id: reservation.id, organization_signup_link_id: reservation.organization_signup_link_id }.compact)
  end

  def render_error(error)
    render_api_error(error.code, error.message, status: error.status)
  end

  def render_login_request_response
    render json: { message: LOGIN_REQUEST_MESSAGE }, status: :ok
  end

  def record_auth_failure!(action, email: nil, error:)
    record_operation!(
      operation_type: action,
      result: "failure",
      metadata: {
        email_identifier: OperationLogs::EmailIdentifier.call(email),
        code: error.code,
        status: error.status,
        reason: error.message
      }
    )
  end

  def normalize_email(email)
    Auth::MagicLinks.normalize_email(email)
  end

  # 申し込みに使われた公開の招待リンク。個別の招待コードなら nil。
  def signup_link
    return @signup_link if defined?(@signup_link)

    @signup_link = OrganizationSignupLink.with_code(params[:invite_code])
  end

  def auth_magic_links
    @auth_magic_links ||= Auth::MagicLinks.new
  end

  def login_organization_for(user)
    user.organization_memberships.active.includes(:organization).order(:organization_id).first&.organization
  end

  def rate_limit_auth_request!
    checks = [
      rate_limit_result("auth-ip", request.remote_ip, AUTH_REQUEST_IP_LIMIT, AUTH_REQUEST_IP_PERIOD)
    ]
    normalized_email = normalize_email(params[:email])
    checks << rate_limit_result("auth-email", normalized_email, AUTH_REQUEST_EMAIL_LIMIT, AUTH_REQUEST_EMAIL_PERIOD) if normalized_email.present?
    if action_name == "create" && params[:invite_code].present?
      if signup_link.nil?
        checks << rate_limit_result("auth-invite", params[:invite_code], AUTH_REQUEST_INVITE_LIMIT, AUTH_REQUEST_INVITE_PERIOD)
      elsif checks.all?(&:allowed?)
        # 個人の制限を超えた申し込みまで数えると、1人の連打で全員の枠が尽きる。
        checks << rate_limit_result("auth-signup-link", signup_link.id, AUTH_REQUEST_SIGNUP_LINK_LIMIT, AUTH_REQUEST_SIGNUP_LINK_PERIOD)
      end
    end

    reject_rate_limited_request!(checks)
  end

  def rate_limit_verify_request!
    reject_rate_limited_request!([
      rate_limit_result("auth-verify-ip", request.remote_ip, VERIFY_REQUEST_IP_LIMIT, VERIFY_REQUEST_IP_PERIOD)
    ])
  end

  def rate_limit_result(namespace, key, limit, period)
    Security::RateLimiter.new(
      namespace: namespace,
      key: key,
      limit: limit,
      period: period
    ).call
  end

  def reject_rate_limited_request!(checks)
    limited_result = checks.find { |result| !result.allowed? }
    return if limited_result.nil?

    response.headers["Retry-After"] = limited_result.retry_after.to_s
    render json: { error: "リクエスト数が上限を超えました。しばらく待ってから再試行してください" }, status: :too_many_requests
  end
end
