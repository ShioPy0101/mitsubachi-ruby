module Auth
  # Discord アカウントの連携を始める前の、登録済みのメールアドレスによる本人確認。
  #
  # 盗まれたセッションから別のログイン手段を登録されないよう、連携の開始（DiscordAuthentication#start_linking）に
  # メールで届いた値を求める。値は申請した利用者の連携にだけ使え、ログインには使えない（MagicLinks）。
  module DiscordLinkVerification
    module_function

    # 有効なのは最後に作った値だけ。
    #
    # @return [Array(EmailAuthentication, String)] 記録と、メールで送る値。値そのものは DB に残らない
    # @raise [Failure] すでに連携している
    def issue!(user)
      raw_token = SecureRandom.urlsafe_base64(32)
      # 同時の申請でも有効な値が1つになるよう、利用者の行で直列にする。
      authentication = user.with_lock do
        DiscordAccountLinking.ensure_linkable!(user)
        usable(user).update_all(used_at: Time.current, updated_at: Time.current)
        EmailAuthentication.create!(user: user, email: user.email, token: digest(raw_token), purpose: "discord_link",
          expires_at: MagicLinks::AUTHENTICATION_TOKEN_TTL.from_now)
      end
      [ authentication, raw_token ]
    end

    # 使用済みにはしない。メールのリンクプレビューやセキュリティスキャナーが画面を開いても、本人が使えるようにする。
    #
    # @raise [Failure] 無効な値
    def check!(user, raw_token)
      find!(usable(user), raw_token)
    end

    # 行をロックして使用済みにするので、同時に届いた2つ目は断る。
    #
    # @raise [Failure] 無効な値
    def consume!(user, raw_token)
      EmailAuthentication.transaction { find!(usable(user).lock, raw_token).update!(used_at: Time.current) }
    end

    # 送信後にメールアドレスを変更していれば、前のアドレスに届いた値は使えない。
    def usable(user)
      EmailAuthentication.where(purpose: "discord_link", user: user, email: user.email, used_at: nil).where("expires_at > ?", Time.current)
    end

    # 期限切れ・使用済み・別の利用者の値を区別せずに断る。
    def find!(scope, raw_token)
      authentication = scope.find_by(token: digest(raw_token)) if raw_token.is_a?(String)
      authentication || raise(Failure.new("このリンクは無効です。設定画面から再度連携操作を行ってください。", :gone, code: :discord_link_invalid))
    end

    def digest(raw_token)
      Digest::SHA256.hexdigest(raw_token)
    end
    private_class_method :usable, :find!, :digest
  end
end
