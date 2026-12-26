require "test_helper"
require Rails.root.join("db/migrate/20261227020000_create_x_twitter_accounts")

class CreateXTwitterAccountsTest < ActiveSupport::TestCase
  test "戻してやり直しても schema.rb と同じ構造になる" do
    before = structure
    migrate(:down)
    assert_not connection.table_exists?(:x_twitter_accounts)
    assert_not connection.columns(:users).find { |column| column.name == "email" }.null
    migrate(:up)
    assert_equal before, structure
  ensure
    [ User, XTwitterAccount ].each(&:reset_column_information)
  end

  private

  def connection
    ActiveRecord::Base.connection
  end

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { CreateXTwitterAccounts.new.migrate(direction) }
    connection.schema_cache.clear!
  end

  def structure
    %w[users x_twitter_accounts].index_with do |table|
      [ connection.columns(table).map { |column| [ column.name, column.sql_type, column.null, column.default ] }.sort_by(&:first),
        connection.indexes(table).map { |index| [ index.name, index.columns, index.unique ] }.sort_by(&:first),
        connection.foreign_keys(table).map { |key| [ key.column, key.to_table ] }.sort ]
    end
  end
end
