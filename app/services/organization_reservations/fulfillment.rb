module OrganizationReservations
  # 予約からテナントを作り、招待コードの利用者を最初の管理者にする。
  # 新規登録のメール認証と、ログイン済みの利用者の招待の承諾の両方から使う。
  #
  # 呼び出し側のトランザクションの中で、OrganizationInvite#lock_for_use! の後に呼ぶ。招待コードの消費と同じトランザクションで
  # 確定するので、途中で失敗すれば組織は残らない。
  module Fulfillment
    class Unavailable < StandardError; end

    module_function

    # @return [OrganizationMembership] 作成したテナントの organization_admin の所属
    # @raise [Unavailable] 予約が取り消されたか、すでにテナントを作っている
    def call(invite:, user:, now: Time.current)
      reservation = invite.organization_reservation
      # lock_for_use! で取ったロックのまま、予約の今の状態を読み直す。
      reservation.lock!
      raise Unavailable unless reservation.pending?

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
