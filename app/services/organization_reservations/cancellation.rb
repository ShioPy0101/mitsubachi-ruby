module OrganizationReservations
  # 予約を取り消し、使われていない招待コードを無効にする。
  module Cancellation
    class Unavailable < StandardError; end

    module_function

    # @raise [Unavailable] 予約が完了しているか、すでに取り消されている
    def call(reservation:, now: Time.current)
      reservation.with_lock do
        raise Unavailable unless reservation.pending?

        reservation.revoke_unused_invites!(now)
        reservation.update!(cancelled_at: now)
      end
    end
  end
end
