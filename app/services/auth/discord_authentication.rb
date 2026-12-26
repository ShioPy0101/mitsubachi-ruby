module Auth
  # Discord の OAuth 2.0 による登録とログイン。
  #
  # Discord のユーザー ID が登録済みならログインし、招待リンクにもテナントにも触れない。未登録なら、セルフサービス型招待リンクから
  # 始めた場合だけ、テナントを1つ作って登録する。受付の判定・回数・テナントの作成は OrganizationSignupLinks::Provisioning に任せる。
  #
  # 同じメールアドレスや表示名を手がかりに、既存の利用者と結び付けることはしない。本人だと確かめられないため。
  class DiscordAuthentication
    REGISTRATION_METHOD = "discord"

    Result = Data.define(:user, :reservation)

    def initialize(client: Discord::Client.new)
      @client = client
    end

    # 認可画面の URL を作り、戻ってきたときに照合する状態をサーバー側に保存する。
    #
    # request_token は始めたブラウザの Cookie にだけ置く。別のブラウザで得た認可コードを使わせて、他人のアカウントで
    # ログインさせる攻撃を防ぐ。
    #
    # @return [Array(String, String)] 認可画面の URL と request_token
    # @raise [Failure] 招待リンクが受け付けられない
    def start(invite_code: nil)
      link = signup_link!(invite_code) if invite_code.present?
      state = SecureRandom.urlsafe_base64(32)
      code_verifier = SecureRandom.urlsafe_base64(64)
      request_token = DiscordAuthenticationRequest.issue!(state: state, code_verifier: code_verifier, organization_signup_link: link)
      [ @client.authorization_url(state: state, code_verifier: code_verifier, redirect_uri: redirect_uri), request_token ]
    end

    # @param request_token [String, nil] start で作った値。成否に関わらず一度しか使えない
    # @return [Result] reservation は、この認証で作ったテナントの記録。ログインでは nil
    # @raise [Failure]
    def complete(request_token:, state:, code:)
      # Discord と通信する前に使用済みにする。同時に届いた2つ目は、ここで断る。
      request = DiscordAuthenticationRequest.consume!(token: request_token, state: state)
      raise authorization_failed if request.nil? || code.blank? || !code.is_a?(String)

      # 外部との通信は、行をロックするトランザクションの外で済ませる。
      profile = fetch_profile(code, request.code_verifier)
      login(profile) || register(profile, request.organization_signup_link_id)
    end

    private

    def signup_link!(invite_code)
      link = OrganizationSignupLink.with_code(invite_code)
      raise Failure.new("この招待コードでは、Discordで登録できません", :unauthorized, code: :invalid_invitation) unless link

      SignupLinkFailures.ensure_available!(link, registration_method: REGISTRATION_METHOD)
      link
    end

    def fetch_profile(code, code_verifier)
      @client.fetch_profile(code: code, code_verifier: code_verifier, redirect_uri: redirect_uri)
    rescue Discord::Client::Rejected
      raise authorization_failed
    rescue Discord::Client::Unavailable => error
      Rails.logger.warn("[auth.discord] unavailable #{error.message}")
      raise Failure.new("Discordとの通信に失敗しました。しばらく待ってからやり直してください", :service_unavailable, code: :discord_unavailable)
    end

    # @return [Result, nil] 未登録なら nil
    def login(profile)
      account = DiscordAccount.includes(:user).find_by(discord_user_id: profile.id)
      return unless account

      user = account.user
      raise Failure.new("このユーザーは停止されています", :unauthorized, code: :user_suspended) if user.suspended?
      raise Failure.new("所属する組織がありません", :forbidden, code: :organization_membership_required) unless user.organization_access?

      # users.display_name はサービスの中で本人が変えられる名前なので、Discord の変更では上書きしない。
      account.update!(username: profile.username, display_name: profile.display_name)
      Result.new(user, nil)
    end

    def register(profile, signup_link_id)
      link = OrganizationSignupLink.find_by(id: signup_link_id) if signup_link_id
      raise Failure.new("このDiscordアカウントは登録されていません。招待リンクから新規登録してください", :unauthorized, code: :discord_account_not_registered) unless link

      reservation = OrganizationSignupLinks::Provisioning.call(link: link, registration_method: REGISTRATION_METHOD) { find_or_create_user(profile) }
      Result.new(reservation.registrant_user, reservation)
    rescue OrganizationSignupLink::Unavailable, OrganizationSignupLinks::Provisioning::NotNewUser, ActiveRecord::RecordNotUnique => error
      # 同じ人が別の画面で先に登録を終えていれば、2つ目のテナントは作らずログインにする。
      login(profile) || raise(registration_failure(error))
    end

    # リンクをロックした後に呼ばれる。待っている間に登録が終わっていれば、その利用者を返して Provisioning に断らせる。
    def find_or_create_user(profile)
      account = DiscordAccount.find_by(discord_user_id: profile.id)
      return account.user if account

      user = User.new(password: SecureRandom.base64(32), display_name: profile.display_name)
      user.build_discord_account(discord_user_id: profile.id, username: profile.username, display_name: profile.display_name)
      user.save!
      user
    end

    def registration_failure(error)
      case error
      when OrganizationSignupLink::Unavailable then SignupLinkFailures.unavailable(error.reason)
      when OrganizationSignupLinks::Provisioning::NotNewUser then SignupLinkFailures.new_users_only
      else SignupLinkFailures.registration_conflict
      end
    end

    def authorization_failed
      Failure.new("Discordの認証を確認できませんでした。もう一度やり直してください", :unauthorized, code: :discord_authorization_failed)
    end

    # Discord に登録したコールバック URL と完全に一致する必要がある。
    def redirect_uri
      "#{ENV.fetch("FRONTEND_URL").chomp("/")}/auth/discord/callback"
    end
  end
end
