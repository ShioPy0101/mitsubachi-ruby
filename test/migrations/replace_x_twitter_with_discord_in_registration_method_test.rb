require "test_helper"
require Rails.root.join("db/migrate/20261227070000_replace_x_twitter_with_discord_in_registration_method")

class ReplaceXTwitterWithDiscordInRegistrationMethodTest < ActiveSupport::TestCase
  test "X のみのリンクだけを Discord のみに変え、ほかの登録方法は変えない" do
    links = %w[any email discord].index_with do |method|
      OrganizationSignupLink.create!(admin_name: method, registration_method: method, ai_usage_policy: ai_usage_policies(:browser), created_by_user: users(:two))
    end
    migrate(:down)
    assert_equal %w[any email x_twitter], methods_of(links)
    migrate(:up)
    assert_equal %w[any email discord], methods_of(links)
  end

  private

  def migrate(direction)
    ActiveRecord::Migration.suppress_messages { ReplaceXTwitterWithDiscordInRegistrationMethod.new.migrate(direction) }
  end

  def methods_of(links)
    links.values.map { |link| link.reload.registration_method }
  end
end
