module OrganizationSignupLinks
  # セルフサービス型招待リンクで、認証を終えた新規の利用者にテナントを1つ作る。
  #
  # 受付の判定・重複の防止・初期設定の適用・テナントの作成・残り回数の消費を、1つのトランザクションで行う。
  # 途中で失敗すればすべて取り消され、回数も減らない。本人確認の方法には関わらないので、認証方式ごとの処理は
  # 使った方式の名前と、利用者を返すブロックだけを渡す。
  #
  # ロックはリンク → 利用者の順に取る。管理者の操作はリンクだけをロックするので、互いに待ち合わない。
  module Provisioning
    # すでに登録を終えているか、停止されている利用者。リンクは新規の利用者だけが使える。
    class NotNewUser < StandardError; end

    module_function

    # @param link [OrganizationSignupLink]
    # @param registration_method [String] 本人確認に使った方式。途中でリンクの設定が変わっても、確定する時点の設定に従う
    # @param referral_route [Array<Hash>, nil] 紹介リンクの経路（ReferralRoute）。記録するだけで、受付の判定には使わない
    # @yieldreturn [User] 本人確認を終えた、保存済みの利用者。受付できると確かめた後に呼ぶので、断る場合は利用者を作らない
    # @return [OrganizationReservation] 作成したテナントの記録
    # @raise [OrganizationSignupLink::Unavailable] 無効化・期限切れ・残り0回・許可していない認証方式
    # @raise [NotNewUser]
    def call(link:, registration_method:, referral_route: nil)
      OrganizationSignupLink.transaction do
        link.lock!
        # ロックを待つ間に期限が過ぎることがあるので、時刻はロックの後に決める。
        now = Time.current
        link.ensure_available!(registration_method: registration_method, now: now)
        user = yield
        user.lock!
        raise NotNewUser unless new_user?(user)

        # 個別の招待に申し込んだまま終えていない利用者には、参加していない組織が仮に入っている。
        user.update!(organization: nil) if user.organization_id
        reservation = link.organization_reservations.create!(admin_name: link.admin_name, ai_usage_policy: link.ai_usage_policy,
          audio_only_uploads: link.audio_only_uploads, created_by_user: link.created_by_user, registrant_user: user,
          referral_route: referral_route)
        OrganizationReservations::TenantCreation.call(reservation: reservation, user: user, now: now)
        link.consume!
        reservation
      end
    end

    # user が nil（未登録）か、登録を終えたことが無ければ true。
    def new_user?(user)
      user.nil? || User.active.registration_incomplete.exists?(id: user.id)
    end
  end
end
