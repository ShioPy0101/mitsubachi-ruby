require "test_helper"
require Rails.root.join("db/migrate/20261228010000_add_referral_route_to_signups")

class AddReferralRouteToSignupsTest < ActiveSupport::TestCase
  MODELS = [ DiscordAuthenticationRequest, OrganizationReservation ].freeze

  test "戻してやり直しても schema.rb と同じ構造になり、既存の記録は直接の登録として残る" do
    token = DiscordAuthenticationRequest.issue!(state: "state", code_verifier: "verifier")
    before = structure
    migrate(:down)
    MODELS.each { |model| assert_not model.column_names.include?("referral_route") }
    migrate(:up)
    assert_equal before, structure
    assert_nil DiscordAuthenticationRequest.consume!(token: token, state: "state").referral_route
  ensure
    MODELS.each(&:reset_column_information)
  end

  private

  def connection
    ActiveRecord::Base.connection
  end

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { AddReferralRouteToSignups.new.migrate(direction) }
    connection.schema_cache.clear!
    MODELS.each(&:reset_column_information)
  end

  def structure
    MODELS.map(&:table_name).map do |table|
      [ connection.columns(table).map { |column| [ column.name, column.sql_type, column.null, column.default ] }.sort_by(&:first),
        connection.check_constraints(table).map { |check| [ check.name, check.expression ] }.sort ]
    end
  end
end
