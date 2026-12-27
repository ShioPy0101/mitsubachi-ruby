require "test_helper"
require Rails.root.join("db/migrate/20261227050000_create_discord_accounts")
require Rails.root.join("db/migrate/20261227060000_create_discord_authentication_requests")
require Rails.root.join("db/migrate/20261227080000_drop_x_twitter_tables")
require Rails.root.join("db/migrate/20261228010000_add_referral_route_to_signups")

class ReplaceXTwitterWithDiscordTablesTest < ActiveSupport::TestCase
  MIGRATIONS = [ CreateDiscordAccounts, CreateDiscordAuthenticationRequests, DropXTwitterTables, AddReferralRouteToSignups ].freeze
  DISCORD_TABLES = %w[discord_accounts discord_authentication_requests].freeze
  X_TABLES = %w[x_twitter_accounts x_twitter_authentication_requests].freeze

  test "戻すと X のテーブルに入れ替わり、やり直すと schema.rb と同じ構造になる" do
    before = structure
    migrate(:down)
    assert_equal [ X_TABLES, [] ], [ existing(X_TABLES), existing(DISCORD_TABLES) ]
    migrate(:up)
    assert_equal [ [], DISCORD_TABLES ], [ existing(X_TABLES), existing(DISCORD_TABLES) ]
    assert_equal before, structure
  ensure
    [ DiscordAccount, DiscordAuthenticationRequest, OrganizationReservation ].each(&:reset_column_information)
  end

  private

  def connection
    ActiveRecord::Base.connection
  end

  def existing(tables)
    tables.select { |table| connection.table_exists?(table) }
  end

  def migrate(direction)
    migrations = direction == :down ? MIGRATIONS.reverse : MIGRATIONS
    ActiveRecord::Migration.suppress_messages { migrations.each { |migration| migration.new.migrate(direction) } }
    connection.schema_cache.clear!
  end

  def structure
    DISCORD_TABLES.index_with do |table|
      [ connection.columns(table).map { |column| [ column.name, column.sql_type, column.null, column.default ] }.sort_by(&:first),
        connection.indexes(table).map { |index| [ index.name, index.columns, index.unique ] }.sort_by(&:first),
        connection.check_constraints(table).map { |check| [ check.name, check.expression ] }.sort,
        connection.foreign_keys(table).map { |key| [ key.column, key.to_table, key.on_delete.to_s ] }.sort ]
    end
  end
end
