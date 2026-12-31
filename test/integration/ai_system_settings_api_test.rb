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

  test "行が無いときは4項目の既定値を返す" do
    sign_in_with_magic_link(@admin)
    get @path
    assert_response :ok
    body = response.parsed_body
    assert_equal 150.megabytes, body.dig("data", "max_source_bytes")
    assert_equal [ 1.megabyte, 500.megabytes ], body.dig("ranges", "max_source_bytes").values_at("minimum", "maximum")
    assert_equal [ true, 18, 1.0 ], body.fetch("data").values_at("compression_enabled", "compression_threshold_db", "audio_speed")
    assert_equal [ 1_000, { "minimum" => 250, "maximum" => 1_000 } ], [ body.dig("data", "maximum_pause_ms"), body.dig("ranges", "maximum_pause_ms") ]
    assert_equal [ 20, 6.hours.in_milliseconds.to_i, 1000 ], body.fetch("data").values_at("max_sources", "max_source_duration_ms", "max_segments")
  end

  test "変更を監査ログに残し、範囲外と競合を拒否する" do
    sign_in_with_magic_link(@admin)
    patch @path, params: { max_source_bytes: 200.megabytes, max_sources: 25, max_source_duration_ms: 8.hours.in_milliseconds.to_i, max_segments: 750, compression_enabled: false, compression_threshold_db: 25, audio_speed: 1.25, maximum_pause_ms: 600, lock_version: 0 }, as: :json
    assert_response :ok
    assert_equal({ max_source_bytes: 200.megabytes, max_sources: 25, max_source_duration_ms: 8.hours.in_milliseconds.to_i, max_segments: 750 }, AiMaterials::Limits.for_client)
    get @path
    assert_response :ok
    assert_equal [ false, 25, 1.25 ], response.parsed_body.fetch("data").values_at("compression_enabled", "compression_threshold_db", "audio_speed")
    assert_equal [ 25, 8.hours.in_milliseconds.to_i, 750 ], response.parsed_body.fetch("data").values_at("max_sources", "max_source_duration_ms", "max_segments")
    event = AiAuditEvent.where(operation: "ai_system_settings").sole
    assert_equal "system_settings_updated", event.event
    assert_nil event.organization_id
    assert_equal [ 150.megabytes, 200.megabytes ], event.details.dig("changes", "max_source_bytes")
    assert_equal [ 20, 25 ], event.details.dig("changes", "max_sources")
    assert_equal [ 6.hours.in_milliseconds.to_i, 8.hours.in_milliseconds.to_i ], event.details.dig("changes", "max_source_duration_ms")
    assert_equal [ 1000, 750 ], event.details.dig("changes", "max_segments")
    assert_equal [ true, false ], event.details.dig("changes", "compression_enabled")
    assert_equal [ 18, 25 ], event.details.dig("changes", "compression_threshold_db")
    assert_equal [ 1_000, 600 ], event.details.dig("changes", "maximum_pause_ms")
    assert_equal 600, response.parsed_body.dig("data", "maximum_pause_ms")

    patch @path, params: { max_source_bytes: 300.megabytes, lock_version: 0 }, as: :json
    assert_response :conflict
    patch @path, params: { max_source_bytes: 600.megabytes, lock_version: 1 }, as: :json
    assert_response :unprocessable_content
    patch @path, params: { max_source_bytes: "1", lock_version: 1 }, as: :json
    assert_response :unprocessable_content
    { max_sources: 0, max_source_duration_ms: 12.hours.in_milliseconds.to_i + 1, max_segments: 1001, compression_enabled: "false", compression_threshold_db: 81, audio_speed: 2.01, maximum_pause_ms: 249 }.each do |key, value|
      patch @path, params: { key => value, lock_version: 1 }, as: :json
      assert_response :unprocessable_content
    end
    patch @path, params: { maximum_pause_ms: 1_001, lock_version: 1 }, as: :json
    assert_response :unprocessable_content
    assert_equal 200.megabytes, AiSystemSetting.current.max_source_bytes
    assert_equal 1, AiAuditEvent.where(operation: "ai_system_settings").count
  end
end
