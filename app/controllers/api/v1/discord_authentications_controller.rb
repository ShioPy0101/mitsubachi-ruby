# Discord による登録とログイン。
#
# Discord からはフロントエンドの画面に戻り、その画面が認可コードを callback へ送る。メールのリンクと同じく、CSRF 対策の効いた POST で
# セッションを作れる。途中の状態はサーバー側（DiscordAuthenticationRequest）にあり、Cookie セッションには識別用のランダムな ID だけを置く。
class Api::V1::DiscordAuthenticationsController < ApplicationController
  include AuthenticatedSessionResponse

  REQUEST_IP_LIMIT = 20
  REQUEST_IP_PERIOD = 10.minutes
  SESSION_KEY = :discord_authentication
  PROVIDER = "discord"

  before_action :require_configuration!, only: %i[create callback]
  before_action :rate_limit!, only: %i[create callback]

  rescue_from Auth::Failure, with: :render_failure

  # 認証情報を設定していない環境では、画面にボタンを出さない。
  def show
    render json: { enabled: Discord::Client.configured? }
  end

  def create
    # 招待リンクは新規の利用者専用。ログイン中の人が、Discord で別のアカウントとテナントを作れないようにする。
    raise Auth::SignupLinkFailures.new_users_only if params[:invite_code].present? && current_user

    url, session[SESSION_KEY] = authentication.start(invite_code: params[:invite_code])
    render json: { authorization_url: url }
  end

  def callback
    # Cookie から消すのは後片付け。一度しか使えないことは、サーバー側で使用済みにすることで保証する。
    request_token = session.delete(SESSION_KEY)
    result = authentication.complete(request_token: request_token, state: params[:state], code: params[:code])
    render_authenticated_user(result.user, reservation: result.reservation, metadata: { provider: PROVIDER },
      operation_type: result.reservation ? "auth.registration_verified" : "auth.login_succeeded")
  end

  private

  def authentication
    Auth::DiscordAuthentication.new
  end

  def require_configuration!
    return if Discord::Client.configured?

    render_api_error(:discord_unavailable, "Discordによる認証は利用できません", status: :service_unavailable)
  end

  def rate_limit!
    result = Security::RateLimiter.new(namespace: "auth-discord-#{action_name}", key: request.remote_ip, limit: REQUEST_IP_LIMIT, period: REQUEST_IP_PERIOD).call
    return if result.allowed?

    response.headers["Retry-After"] = result.retry_after.to_s
    render_api_error(:rate_limited, "リクエスト数が上限を超えました。しばらく待ってから再試行してください", status: :too_many_requests)
  end

  def render_failure(error)
    record_operation!(operation_type: "auth.discord_#{action_name == "create" ? "request" : "verification"}_failed", result: "failure",
      metadata: { provider: PROVIDER, code: error.code, status: error.status, reason: error.message })
    render_api_error(error.code, error.message, status: error.status)
  end
end
