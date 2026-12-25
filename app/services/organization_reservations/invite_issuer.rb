module OrganizationReservations
  # 予約の招待コードを発行する。使われていない前のコードは取り消す。
  module InviteIssuer
    class Unavailable < StandardError; end

    module_function

    def call(reservation:, actor:, expires_at:, email: nil, now: Time.current)
      reservation.with_lock do
        raise Unavailable unless reservation.pending?

        reservation.organization_invites.where(used_at: nil, revoked_at: nil).order(:id).lock.each { |invite| invite.update!(revoked_at: now) }
        reservation.organization_invites.create!(code: OrganizationInvite.generate_code, email: email.presence, role: :organization_admin,
          expires_at: expires_at || OrganizationInvite::DEFAULT_TTL.from_now, invited_by_user: actor)
      end
    end
  end
end
