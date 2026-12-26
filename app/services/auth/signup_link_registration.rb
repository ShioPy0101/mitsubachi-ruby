module Auth
  # セルフサービス型招待リンクの、メール認証による登録。
  #
  # ここで扱うのはメールアドレスの確認だけ。受付の判定・回数・重複の防止・テナントの作成は、認証方式を知らない
  # OrganizationSignupLinks::Provisioning に任せる。
  #
  # リンクは誰でも手に入るので、メールアドレスを確かめるまで利用者を作ったり変えたりしない。他人のアドレスで申し込んでも、
  # その人の表示名・ログイン・個別の招待には影響しない。
  class SignupLinkRegistration
    # リンクが受け付けられるかを確かめる。回数は減らさない。
    def self.ensure_available!(link)
      link.ensure_available!
    rescue OrganizationSignupLink::Unavailable => error
      raise unavailable_failure(error.reason)
    end

    def self.unavailable_failure(reason)
      message, code = {
        revoked: [ "この招待リンクは無効になっています", :invitation_revoked ],
        expired: [ "招待リンクの有効期限が切れています", :invitation_expired ],
        exhausted: [ "この招待リンクは利用可能回数の上限に達しました", :invitation_exhausted ]
      }.fetch(reason)
      MagicLinks::Failure.new(message, :unauthorized, code: code)
    end

    # 確認メールに載せるトークンを発行する。
    #
    # @return [MagicLinks::RequestResult, nil] 登録済みの利用者のアドレスなら nil（呼び出し側が登録の有無を応答に出さずに扱う）
    # @raise [MagicLinks::Failure]
    def request(link:, email:, display_name:)
      self.class.ensure_available!(link)
      user = find_user(email)
      return unless OrganizationSignupLinks::Provisioning.new_user?(user)

      assign_profile(user || new_user(email), display_name)
      raw_token = SecureRandom.urlsafe_base64(32)
      now = Time.current
      authentication = EmailAuthentication.transaction do
        # 同じ人の送り直し。別のアドレスは別の人の申し込みかもしれないので、止めない。
        EmailAuthentication.where(email: email, purpose: "registration", used_at: nil).where.not(organization_signup_link_id: nil)
                           .update_all(used_at: now, updated_at: now)
        EmailAuthentication.create!(email: email, token: Digest::SHA256.hexdigest(raw_token), expires_at: now + MagicLinks::AUTHENTICATION_TOKEN_TTL,
          purpose: "registration", delivery_token: raw_token, organization_signup_link: link, display_name: display_name)
      end
      MagicLinks::RequestResult.new(email: email, token: raw_token, user: nil, organization: nil, organizations: [],
        organization_invite: nil, organization_signup_link: link, authentication: authentication)
    end

    # メールアドレスを確かめた利用者にテナントを作る。authentication の行をロックしたトランザクションの中で呼ぶ。
    #
    # @return [OrganizationReservation]
    # @raise [MagicLinks::Failure] 失敗すると呼び出し側のトランザクションごと取り消すので、メールのリンクは使用済みにならない
    def complete(authentication)
      OrganizationSignupLinks::Provisioning.call(link: authentication.organization_signup_link) { verified_user(authentication) }
    rescue OrganizationSignupLink::Unavailable => error
      raise self.class.unavailable_failure(error.reason)
    rescue OrganizationSignupLinks::Provisioning::NotNewUser
      raise MagicLinks::Failure.new("この招待リンクは新規登録専用です。登録済みの方はログインしてください", :conflict, code: :new_users_only)
    rescue ActiveRecord::RecordNotUnique
      # 別のリンクやメールで、同じ人の登録が同時に終わった。
      raise MagicLinks::Failure.new("登録を完了できませんでした。登録済みの場合はログインしてください", :conflict, code: :registration_conflict)
    end

    private

    def verified_user(authentication)
      user = find_user(authentication.email)
      # 登録済みの利用者には触れず、Provisioning に断らせる。
      return user unless OrganizationSignupLinks::Provisioning.new_user?(user)

      user ||= new_user(authentication.email)
      assign_profile(user, authentication.display_name)
      user.save!
      user
    end

    def find_user(email)
      User.find_by("LOWER(email) = ?", email)
    end

    def new_user(email)
      User.new(email: email, password: SecureRandom.base64(32))
    end

    # 保存する前に入力を確かめる。個別の招待に申し込んだときの仮の組織が残っていると、その組織の中で表示名の重複を調べてしまう。
    def assign_profile(user, display_name)
      user.organization = nil
      user.display_name = display_name if display_name.present?
      return if user.valid?

      raise MagicLinks::Failure.new("メールアドレスと表示名を確認してください", :bad_request)
    end
  end
end
