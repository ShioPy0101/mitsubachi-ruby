require "test_helper"
require Rails.root.join("db/migrate/20261227010000_create_organization_signup_links")

require Rails.root.join("db/migrate/20261227030000_create_x_twitter_authentication_requests")
require Rails.root.join("db/migrate/20261227040000_add_registration_method_to_organization_signup_links")
require Rails.root.join("db/migrate/20261227060000_create_discord_authentication_requests")
require Rails.root.join("db/migrate/20261227070000_replace_x_twitter_with_discord_in_registration_method")
require Rails.root.join("db/migrate/20261227080000_drop_x_twitter_tables")
require Rails.root.join("db/migrate/20261228010000_add_referral_route_to_signups")

class CreateOrganizationSignupLinksTest < ActiveSupport::TestCase
  # このテーブルに依存する後の migration も、新しい順に戻してから古い順にやり直す。
  MIGRATIONS = [ CreateOrganizationSignupLinks, CreateXTwitterAuthenticationRequests, AddRegistrationMethodToOrganizationSignupLinks,
    CreateDiscordAuthenticationRequests, ReplaceXTwitterWithDiscordInRegistrationMethod,
    DropXTwitterTables, AddReferralRouteToSignups ].freeze
  TABLES = %w[organization_signup_links organization_reservations email_authentications].freeze

  # テスト DB は schema.rb から作るので、戻してやり直した結果と比べると、migration と schema.rb の食い違いが分かる。
  test "戻してやり直しても schema.rb と同じ構造になり、既存の予約を残す" do
    reservation = OrganizationReservation.create!(admin_name: "既存の予約", ai_usage_policy: ai_usage_policies(:browser), created_by_user: users(:two))
    before = structure
    migrate(:down)
    assert_not connection.table_exists?(:organization_signup_links)
    migrate(:up)
    assert_equal before, structure
    assert_equal [ "既存の予約", nil, nil ], reservation.reload.attributes.values_at("admin_name", "organization_signup_link_id", "registrant_user_id")
  ensure
    reset_columns
  end

  private

  def connection
    ActiveRecord::Base.connection
  end

  def migrate(direction)
    migrations = direction == :down ? MIGRATIONS.reverse : MIGRATIONS
    ActiveRecord::Migration.suppress_messages { migrations.each { |migration| migration.new.migrate(direction) } }
    connection.schema_cache.clear!
    reset_columns
  end

  def reset_columns
    [ OrganizationSignupLink, OrganizationReservation, EmailAuthentication ].each(&:reset_column_information)
  end

  def structure
    TABLES.index_with do |table|
      {
        columns: connection.columns(table).map { |column| [ column.name, column.sql_type, column.null, column.default ] }.sort,
        indexes: connection.indexes(table).map { |index| [ index.name, index.columns, index.unique ] }.sort,
        checks: connection.check_constraints(table).map { |check| [ check.name, check.expression ] }.sort,
        foreign_keys: connection.foreign_keys(table).map { |key| [ key.column, key.to_table, key.on_delete.to_s ] }.sort
      }
    end
  end
end
