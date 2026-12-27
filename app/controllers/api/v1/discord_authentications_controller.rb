# Discord による登録とログイン。アカウント連携の確定もここで受け付ける。
#
# Discord からはフロントエンドの画面に戻り、その画面が認可コードを callback へ送る。メールのリンクと同じく、CSRF 対策の効いた POST で
# セッションを作れる。途中の状態はサーバー側（DiscordAuthenticationRequest）にあり、Cookie セッションには識別用のランダムな ID だけを置く。
class Api::V1::DiscordAuthenticationsController < ApplicationController
  include AuthenticatedSessionResponse
  include DiscordAuthenticationFlow

  before_action :require_configuration!, only: %i[create callback]
  before_action :rate_limit!, only: %i[create callback]

  # 認証情報を設定していない環境では、画面にボタンを出さない。
  def show
    render json: { enabled: Discord::Client.configured? }
  end

  def create
    # 招待リンクは新規の利用者専用。ログイン中の人が、Discord で別のアカウントとテナントを作れないようにする。
    raise Auth::SignupLinkFailures.new_users_only if params[:invite_code].present? && current_user

    # 経路は入れ子の値なので、params ではなく JSON のまま受け取り、形式は ReferralRoute で確かめる。
    url, session[SESSION_KEY] = Auth::DiscordAuthentication.new.start(invite_code: params[:invite_code],
      referral_route: request.request_parameters["referral_route"])
    render json: { authorization_url: url }
  end

  # Discord に登録する戻り先を1つにするため、登録・ログイン・連携のどれを確定するかは、始めたときにサーバーへ保存した内容で決める。
  # ブラウザから指定させると、ログインのつもりの利用者に連携をさせられる。
  def callback
    # Cookie から消すのは後片付け。一度しか使えないことは、サーバー側で使用済みにすることで保証する。
    request_token = session.delete(SESSION_KEY)
    result = Auth::DiscordAuthentication.new.complete(request_token: request_token, state: params[:state], code: params[:code], current_user: current_user)
    return render_linked(result.user) if result.linked

    render_authenticated_user(result.user, reservation: result.reservation, metadata: { provider: PROVIDER },
      operation_type: result.reservation ? "auth.registration_verified" : "auth.login_succeeded")
  end

  private

  # ログイン中の利用者は変わらないので、セッションは作り直さない。
  def render_linked(user)
    record_operation!(operation_type: "user.discord_account_linked", target: user, metadata: { provider: PROVIDER })
    render json: { message: "Discordアカウントを連携しました", linked: true, user: user.slice(:id, :email, :display_name), created_organization: nil }
  end

  def failure_operation_type
    action_name == "create" ? "auth.discord_request_failed" : "auth.discord_verification_failed"
  end
end
