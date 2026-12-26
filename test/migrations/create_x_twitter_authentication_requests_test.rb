require "test_helper"
require Rails.root.join("db/migrate/20261227030000_create_x_twitter_authentication_requests")

class CreateXTwitterAuthenticationRequestsTest < ActiveSupport::TestCase
  test "戻してやり直しても schema.rb と同じ構造になる" do
    before = structure
    migrate(:down)
    assert_not connection.table_exists?(:x_twitter_authentication_requests)
    migrate(:up)
    assert_equal before, structure
  ensure
    XTwitterAuthenticationRequest.reset_column_information
  end

  private

  def connection
    ActiveRecord::Base.connection
  end

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { CreateXTwitterAuthenticationRequests.new.migrate(direction) }
    connection.schema_cache.clear!
  end

  def structure
    table = :x_twitter_authentication_requests
    [ connection.columns(table).map { |column| [ column.name, column.sql_type, column.null, column.default ] }.sort_by(&:first),
      connection.indexes(table).map { |index| [ index.name, index.columns, index.unique ] }.sort_by(&:first),
      connection.check_constraints(table).map { |check| [ check.name, check.expression ] },
      connection.foreign_keys(table).map { |key| [ key.column, key.to_table, key.on_delete ] } ]
  end
end
