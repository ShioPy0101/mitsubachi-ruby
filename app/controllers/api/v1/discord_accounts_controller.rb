# ログイン中の利用者による、Discord アカウントの連携と解除。
#
# どちらもログインの手段を変えるので、盗まれたセッションだけではできないようにする。連携には登録済みのメールアドレスでの
# 本人確認（DiscordLinkVerificationsController）を、解除には直前のログインを求める。連携の確定は、ログインと同じ callback
# （DiscordAuthenticationsController）で受け付ける。
class Api::V1::DiscordAccountsController < ApplicationController
  include DiscordAuthenticationFlow

  before_action :authenticate_user!
  before_action :require_recent_authentication!, only: :destroy
  before_action :require_configuration!, only: :create
  before_action :rate_limit!

  def create
    url, session[SESSION_KEY] = Auth::DiscordAuthentication.new.start_linking(user: current_user, email_token: params[:token])
    render json: { authorization_url: url }
  end

  # Discord の認証情報を外した環境でも、連携の解除はできるようにする。
  def destroy
    Auth::DiscordAccountLinking.unlink!(current_user)
    record_operation!(operation_type: "user.discord_account_unlinked", target: current_user, metadata: { provider: PROVIDER })
    head :no_content
  end

  private

  def failure_operation_type
    action_name == "create" ? "user.discord_account_link_failed" : "user.discord_account_unlink_failed"
  end
end
