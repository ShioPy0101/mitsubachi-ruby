require "test_helper"
require Rails.root.join("db/migrate/20261227090000_add_user_to_email_authentications")

class AddUserToEmailAuthenticationsTest < ActiveSupport::TestCase
  test "戻してやり直しても schema.rb と同じ構造になり、既存のログイン用のリンクを残す" do
    login = EmailAuthentication.create!(email: "kept@example.com", token: "kept", purpose: "login", expires_at: 1.hour.from_now)
    before = structure
    migrate(:down)
    assert_not connection.column_exists?(:email_authentications, :user_id)
    migrate(:up)
    assert_equal before, structure
    assert_equal [ "login", nil ], login.reload.attributes.values_at("purpose", "user_id")
  ensure
    EmailAuthentication.reset_column_information
  end

  private

  def connection
    ActiveRecord::Base.connection
  end

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { AddUserToEmailAuthentications.new.migrate(direction) }
    connection.schema_cache.clear!
    EmailAuthentication.reset_column_information
  end

  def structure
    table = :email_authentications
    {
      columns: connection.columns(table).map { |column| [ column.name, column.sql_type, column.null, column.default ] }.sort_by(&:first),
      indexes: connection.indexes(table).map { |index| [ index.name, index.columns, index.unique ] }.sort,
      checks: connection.check_constraints(table).map { |check| [ check.name, check.expression ] }.sort,
      foreign_keys: connection.foreign_keys(table).map { |key| [ key.column, key.to_table, key.on_delete.to_s ] }.sort
    }
  end
end
