module OrganizationReservations
  # 予約の設定でテナントを作り、user を最初の管理者にして予約を完了する。
  # 個別の招待コード（Fulfillment）と、セルフサービス型招待リンク（OrganizationSignupLinks::Provisioning）で共通。
  #
  # 利用の可否は判断しない。呼び出し側が、利用権の行をロックして確かめた同じトランザクションの中で呼ぶ。
  module TenantCreation
    module_function

    # @return [OrganizationMembership] 作成したテナントの organization_admin の所属
    def call(reservation:, user:, now: Time.current)
      organization = Organization.create!(name: reservation.tenant_name(user), ai_usage_policy: reservation.ai_usage_policy,
        audio_only_uploads: reservation.audio_only_uploads)
      membership = OrganizationMembership.create!(user: user, organization: organization, role: :organization_admin, status: :active, joined_at: now)
      reservation.update!(organization: organization, completed_at: now)
      # users.organization_id は移行中の互換の列。所属の無かった利用者には、従来の登録と同じく最初の組織を入れる。
      user.update!(organization: organization) if user.organization_id.nil?
      membership
    end
  end
end
