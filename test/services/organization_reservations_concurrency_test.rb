require "test_helper"

class OrganizationReservationsConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  test "同じ招待コードを別々の利用者が同時に承諾しても、テナントは1つだけ作る" do
    suffix = SecureRandom.hex(4)
    users = Array.new(2) { |index| User.create!(email: "reserve-#{suffix}-#{index}@example.com", password: SecureRandom.hex(16)) }
    reservation = OrganizationReservation.create!(admin_name: suffix, organization_name: suffix, ai_usage_policy: ai_usage_policies(:browser), created_by_user: users.first)
    invite = OrganizationReservations::InviteIssuer.call(reservation: reservation, actor: users.first, expires_at: nil)
    gate = Queue.new
    threads = users.map do |user|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          gate.pop
          OrganizationInvitations::AcceptanceService.call(token: invite.code, user: User.find(user.id))
          :created
        rescue OrganizationInvitations::AcceptanceService::Failure
          :refused
        end
      end
    end
    users.size.times { gate << true }
    assert_equal({ created: 1, refused: 1 }, threads.map(&:value).tally)
    assert_equal 1, Organization.where(name: suffix).count
  ensure
    ids = Organization.where(name: suffix).ids
    OrganizationInvite.where(organization_reservation: reservation).delete_all
    OrganizationReservation.where(admin_name: suffix).delete_all
    OrganizationMembership.where(organization_id: ids).delete_all
    User.where(id: users.map(&:id)).delete_all
    Organization.where(id: ids).delete_all
  end
end
