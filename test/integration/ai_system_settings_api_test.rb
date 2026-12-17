require "test_helper"

class AiSystemSettingsApiTest < ActionDispatch::IntegrationTest
  setup do
    @path = "/api/v1/system_admin/ai_system_settings"
    @admin = users(:two)
    @admin.update!(role: :system_admin)
  end

  test "システム管理者以外は利用できない" do
    sign_in_with_magic_link(users(:one))
    get @path
    assert_response :forbidden
    patch @path, params: { max_source_bytes: 2.megabytes, lock_version: 0 }, as: :json
    assert_response :forbidden
    assert_not AiSystemSetting.exists?
  end

  test "行が無いときは既定の150 MBと固定の制約を返す" do
    sign_in_with_magic_link(@admin)
    get @path
    assert_response :ok
    body = response.parsed_body
    assert_equal 150.megabytes, body.dig("data", "max_source_bytes")
    assert_equal [ 1.megabyte, 500.megabytes ], body.dig("ranges", "max_source_bytes").values_at("minimum", "maximum")
    assert_equal AiMaterials::Limits::MAX_SEGMENTS, body.dig("fixed", "max_segments")
  end

  test "変更を監査ログに残し、範囲外と競合を拒否する" do
    sign_in_with_magic_link(@admin)
    patch @path, params: { max_source_bytes: 200.megabytes, lock_version: 0 }, as: :json
    assert_response :ok
    assert_equal 200.megabytes, AiMaterials::Limits.max_source_bytes
    event = AiAuditEvent.where(operation: "ai_system_settings").sole
    assert_equal "system_settings_updated", event.event
    assert_nil event.organization_id
    assert_equal [ 150.megabytes, 200.megabytes ], event.details.dig("changes", "max_source_bytes")

    patch @path, params: { max_source_bytes: 300.megabytes, lock_version: 0 }, as: :json
    assert_response :conflict
    patch @path, params: { max_source_bytes: 600.megabytes, lock_version: 1 }, as: :json
    assert_response :unprocessable_content
    patch @path, params: { max_source_bytes: "1", lock_version: 1 }, as: :json
    assert_response :unprocessable_content
    assert_equal 200.megabytes, AiSystemSetting.current.max_source_bytes
    assert_equal 1, AiAuditEvent.where(operation: "ai_system_settings").count
  end
end
