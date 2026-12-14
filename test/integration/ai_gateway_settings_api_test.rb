require "test_helper"

class AiGatewaySettingsApiTest < ActionDispatch::IntegrationTest
  PATH = "/api/v1/system_admin/ai_gateway_settings"

  test "組織管理者の旧ロールから上限設定へアクセスできない" do
    actor = users(:one)
    actor.organization_memberships.first.update!(role: :organization_admin)
    sign_in_with_magic_link(actor)

    get PATH
    assert_response :forbidden
    patch PATH, params: { request_limit: 12 }, as: :json
    assert_response :forbidden
  end

  test "システム管理者はGatewayの上限を変更でき、変更を監査に記録する" do
    migration = Rails.root.join("../mitsubachi-go/internal/adapters/collectiondb/migrations/0003_gateway_settings.sql")
    skip "Go の Gateway 設定スキーマが必要です" unless File.file?(migration)

    ApplicationRecord.connection.execute(File.read(migration))
    actor = users(:one)
    actor.update!(role: :system_admin)
    sign_in_with_magic_link(actor)

    get PATH
    assert_response :ok
    assert_equal 20, response.parsed_body.dig("data", "request_limit")

    patch PATH, params: { request_limit: 0, requests_per_minute: 24 }, as: :json
    assert_response :ok
    assert_equal 0, response.parsed_body.dig("data", "request_limit")
    assert_equal 24, response.parsed_body.dig("data", "requests_per_minute")
    event = AiAuditEvent.find_by!(operation: "gateway_settings", actor_user: actor)
    assert_equal [ nil, 24 ], event.details.dig("changes", "requests_per_minute")

    patch PATH, params: { request_limit: nil }, as: :json
    assert_response :unprocessable_content
    assert_equal 0, AiGatewaySetting.find(1).request_limit
  end
end
