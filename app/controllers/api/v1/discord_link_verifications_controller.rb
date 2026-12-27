# Discord アカウントの連携を始める前に、登録済みのメールアドレスへ確認のリンクを送る。
#
# 宛先はリクエストから受け取らない。リンクを使って連携を始めるのは DiscordAccountsController#create。
class Api::V1::DiscordLinkVerificationsController < ApplicationController
  include DiscordAuthenticationFlow

  REQUEST_USER_LIMIT = 5
  REQUEST_USER_PERIOD = 15.minutes

  before_action :authenticate_user!
  before_action :require_configuration!
  before_action :rate_limit!
  before_action :rate_limit_user!, only: :create

  def create
    deliver!(*Auth::DiscordLinkVerification.issue!(current_user))
    record_operation!(operation_type: "user.discord_account_link_requested", target: current_user, metadata: { provider: PROVIDER })
    render json: { message: "確認メールを送信しました" }
  end

  # 画面に連携先を示すために、リンクが有効かどうかだけを確かめる。
  def check
    Auth::DiscordLinkVerification.check!(current_user, params[:token])
    render json: { email: current_user.email }
  end

  private

  # 送信に失敗したことを画面に示せるよう、キューに入れずに送る。
  def deliver!(authentication, token)
    EmailAuthenticationMailer.with(authentication: authentication, token: token).discord_link.deliver_now
  rescue StandardError => error
    SystemEvents::Recorder.record!(event_type: "mail.delivery_failed", severity: "error", source: "mailer", organization: current_user.organization,
      related_user: current_user, target: current_user, request: request, error: error, metadata: { phase: "discord_link_verification" })
    raise Auth::Failure.new("確認メールを送信できませんでした。", :unprocessable_content, code: :email_delivery_failed)
  end

  # 盗まれたセッションから、本人へ大量のメールを送らせない。
  def rate_limit_user!
    render_rate_limited(Security::RateLimiter.new(namespace: "discord-link-user", key: current_user.id, limit: REQUEST_USER_LIMIT, period: REQUEST_USER_PERIOD).call)
  end

  def failure_operation_type
    "user.discord_account_link_failed"
  end
end
