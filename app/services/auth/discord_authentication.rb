module Auth
  # Discord の OAuth 2.0 による登録・ログインと、ログイン中の利用者への連携。
  #
  # Discord のユーザー ID が登録済みならログインし、招待リンクにもテナントにも触れない。未登録なら、セルフサービス型招待リンクから
  # 始めた場合だけ、テナントを1つ作って登録する。受付の判定・回数・テナントの作成は OrganizationSignupLinks::Provisioning に任せる。
  #
  # 連携は、登録済みのメールアドレスで本人確認を済ませた利用者だけが始められる（DiscordLinkVerification）。始めた利用者を
  # サーバー側に保存し、確定する時点でも同じ利用者がログインしていることを求める（DiscordAccountLinking）。
  #
  # 同じメールアドレスや表示名を手がかりに、既存の利用者と結び付けることはしない。本人だと確かめられないため。
  class DiscordAuthentication
    REGISTRATION_METHOD = "discord"

    Result = Data.define(:user, :reservation, :linked) do
      def initialize(user:, reservation: nil, linked: false) = super
    end

    def initialize(client: Discord::Client.new)
      @client = client
    end

    # 認可画面の URL を作り、戻ってきたときに照合する状態をサーバー側に保存する。
    #
    # request_token は始めたブラウザの Cookie にだけ置く。別のブラウザで得た認可コードを使わせて、他人のアカウントで
    # ログインさせる攻撃を防ぐ。
    #
    # @param referral_route [Object, nil] 紹介リンクの経路。ブラウザから届いたままの値
    # @return [Array(String, String)] 認可画面の URL と request_token
    # @raise [Failure] 招待リンクが受け付けられないか、紹介の経路の形式が正しくない
    def start(invite_code: nil, referral_route: nil)
      link = signup_link!(invite_code) if invite_code.present?
      # 直接の登録として記録すると経路の集計を誤るので、壊れた経路は無視せずに断る。
      raise invalid_referral unless referral_route.nil? || (link && ReferralRoute.valid?(referral_route))

      issue_request(organization_signup_link: link, referral_route: referral_route)
    end

    # ログイン中の利用者への連携を始める。メールのリンクはここで使用済みになる。
    #
    # @param user [User] ログイン中の利用者
    # @param email_token [String] DiscordLinkVerification.issue! で作った値
    # @return [Array(String, String)] 認可画面の URL と request_token
    # @raise [Failure] すでに連携しているか、メールのリンクが無効
    def start_linking(user:, email_token:)
      DiscordAccountLinking.ensure_linkable!(user)
      # 途中の状態を保存できなければ、リンクも使用済みにしない。
      DiscordAuthenticationRequest.transaction do
        DiscordLinkVerification.consume!(user, email_token)
        issue_request(user: user)
      end
    end

    # @param request_token [String, nil] start で作った値。成否に関わらず一度しか使えない
    # @param current_user [User, nil] ログイン中の利用者
    # @return [Result] reservation は、この認証で作ったテナントの記録。ログインと連携では nil
    # @raise [Failure]
    def complete(request_token:, state:, code:, current_user: nil)
      # Discord と通信する前に使用済みにする。同時に届いた2つ目は、ここで断る。
      request = DiscordAuthenticationRequest.consume!(token: request_token, state: state)
      raise authorization_failed if request.nil? || code.blank? || !code.is_a?(String)
      # 連携を始めた後にログアウトしたり、別の利用者でログインし直したりしていれば、その利用者には連携しない。
      raise authorization_failed if request.user_id && request.user_id != current_user&.id

      # 外部との通信は、行をロックするトランザクションの外で済ませる。
      profile = fetch_profile(code, request.code_verifier)
      return link_account(current_user, profile) if request.user_id

      login(profile) || register(profile, request)
    end

    private

    def issue_request(**attributes)
      state = SecureRandom.urlsafe_base64(32)
      code_verifier = SecureRandom.urlsafe_base64(64)
      request_token = DiscordAuthenticationRequest.issue!(state: state, code_verifier: code_verifier, **attributes)
      [ @client.authorization_url(state: state, code_verifier: code_verifier, redirect_uri: redirect_uri), request_token ]
    end

    def link_account(user, profile)
      DiscordAccountLinking.link!(user, profile)
      Result.new(user: user, linked: true)
    end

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
      Result.new(user: user)
    end

    def register(profile, request)
      link = OrganizationSignupLink.find_by(id: request.organization_signup_link_id) if request.organization_signup_link_id
      raise Failure.new("このDiscordアカウントは登録されていません。招待リンクから新規登録してください", :unauthorized, code: :discord_account_not_registered) unless link

      reservation = OrganizationSignupLinks::Provisioning.call(link: link, registration_method: REGISTRATION_METHOD,
        referral_route: request.referral_route) { find_or_create_user(profile) }
      Result.new(user: reservation.registrant_user, reservation: reservation)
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

    def invalid_referral
      Failure.new("招待リンクが正しくありません。元のリンクをもう一度開いてください", :bad_request, code: :invalid_referral)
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
