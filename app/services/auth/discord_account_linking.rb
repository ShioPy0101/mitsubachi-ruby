module Auth
  # 登録済みの利用者への Discord アカウントの連携と解除。
  #
  # 連携は、ログイン中の本人が Discord で認証した場合だけ行う。名前やメールアドレスの一致では連携しない。別の利用者が使っている
  # Discord アカウントは移さず、2人の利用者を1つにまとめることもしない。
  #
  # 所属する組織には触れない。ログインの手段と所属は別々に管理する。
  module DiscordAccountLinking
    module_function

    # @raise [Failure] すでに連携している
    def ensure_linkable!(user)
      raise already_linked if user.discord_account
    end

    # @param profile [Discord::Client::Profile] Discord で認証した本人の情報
    # @raise [Failure]
    def link!(user, profile)
      user.with_lock do
        account = DiscordAccount.find_by(discord_user_id: profile.id)
        raise account_taken if account && account.user_id != user.id
        # 別の Discord アカウントへ黙って差し替えない。替えるときは、先に解除してもらう。
        raise already_linked if account.nil? && user.discord_account

        account ||= user.build_discord_account(discord_user_id: profile.id)
        account.update!(username: profile.username, display_name: profile.display_name)
      end
    rescue ActiveRecord::RecordNotUnique
      # 同じ Discord アカウントが、別の利用者の連携か新規登録に同時に使われた。
      raise account_taken
    end

    # 利用者の行をロックし、メールアドレスを空にする変更と同時に行われても、ログインの手段が1つは残るようにする。
    #
    # @raise [Failure]
    def unlink!(user)
      user.with_lock do
        account = user.discord_account
        raise Failure.new("Discordアカウントは連携されていません", :not_found, code: :discord_account_not_linked) unless account
        # 確認の済んでいない変更予定のアドレスではログインできないので、users.email だけを見る。
        raise Failure.new("ほかにログインする方法がないため、連携を解除できません。先にメールアドレスを登録してください", :conflict, code: :last_login_method) if user.email.blank?

        account.destroy!
      end
    end

    def already_linked
      Failure.new("すでにDiscordアカウントと連携しています。変更するには、先に今の連携を解除してください", :conflict, code: :discord_account_already_linked)
    end

    def account_taken
      Failure.new("このDiscordアカウントは、既に別のアカウントと連携されています。", :conflict, code: :discord_account_taken)
    end
    private_class_method :already_linked, :account_taken
  end
end
