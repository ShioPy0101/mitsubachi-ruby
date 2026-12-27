# Discord の認可画面へ移動して戻る処理のうち、ログイン・新規登録・アカウント連携で共通のもの。
#
# どれも同じ場所（SESSION_KEY）に途中の状態の ID を置くので、最後に始めた1つだけを確定できる。
module DiscordAuthenticationFlow
  extend ActiveSupport::Concern

  REQUEST_IP_LIMIT = 20
  REQUEST_IP_PERIOD = 10.minutes
  SESSION_KEY = :discord_authentication
  PROVIDER = "discord"

  included do
    rescue_from Auth::Failure, with: :render_failure
  end

  private

  def require_configuration!
    return if Discord::Client.configured?

    render_api_error(:discord_unavailable, "Discordによる認証は利用できません", status: :service_unavailable)
  end

  def rate_limit!
    render_rate_limited(Security::RateLimiter.new(namespace: "auth-discord-#{controller_name}-#{action_name}", key: request.remote_ip, limit: REQUEST_IP_LIMIT, period: REQUEST_IP_PERIOD).call)
  end

  def render_rate_limited(result)
    return if result.allowed?

    response.headers["Retry-After"] = result.retry_after.to_s
    render_api_error(:rate_limited, "リクエスト数が上限を超えました。しばらく待ってから再試行してください", status: :too_many_requests)
  end

  # 監査ログには理由だけを残し、認可コードや Discord の応答は残さない。
  def render_failure(error)
    record_operation!(operation_type: failure_operation_type, result: "failure",
      metadata: { provider: PROVIDER, code: error.code, status: error.status, reason: error.message })
    render_api_error(error.code, error.message, status: error.status)
  end
end
