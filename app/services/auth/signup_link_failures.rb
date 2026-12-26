module Auth
  # セルフサービス型招待リンクで登録できない理由を、認証方式に関わらず同じ応答にする。
  module SignupLinkFailures
    UNAVAILABLE = {
      revoked: [ "この招待リンクは無効になっています", :invitation_revoked ],
      expired: [ "招待リンクの有効期限が切れています", :invitation_expired ],
      exhausted: [ "この招待リンクは利用可能回数の上限に達しました", :invitation_exhausted ],
      method_not_allowed: [ "この招待リンクでは、選んだ方法で登録できません", :invitation_method_not_allowed ]
    }.freeze

    module_function

    # リンクが受け付けられるかを確かめる。回数は減らさない。
    #
    # @param registration_method [String, nil] 認証方式を選ぶ前の確認では nil
    # @raise [Failure]
    def ensure_available!(link, registration_method: nil)
      link.ensure_available!(registration_method: registration_method)
    rescue OrganizationSignupLink::Unavailable => error
      raise unavailable(error.reason)
    end

    def unavailable(reason)
      message, code = UNAVAILABLE.fetch(reason)
      Failure.new(message, :unauthorized, code: code)
    end

    def new_users_only
      Failure.new("この招待リンクは新規登録専用です。登録済みの方はログインしてください", :conflict, code: :new_users_only)
    end

    # 同じ人の登録が、別のリンクや別の画面で同時に終わった。
    def registration_conflict
      Failure.new("登録を完了できませんでした。登録済みの場合はログインしてください", :conflict, code: :registration_conflict)
    end
  end
end
