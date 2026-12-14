require "test_helper"

class AiProviderQuotaApiTest < ActionDispatch::IntegrationTest
  PATH = "/api/v1/system_admin/ai_provider_quota"

  setup do
    connection = ApplicationRecord.connection
    migration = Rails.root.join("../mitsubachi-go/internal/adapters/collectiondb/migrations/0005_provider_quota_status.sql")
    sql = File.file?(migration) ? File.read(migration) : <<~SQL
      CREATE TABLE ai_provider_quota_status (id integer PRIMARY KEY CHECK (id = 1), report jsonb NOT NULL,
        observed_at timestamptz NOT NULL, updated_at timestamptz NOT NULL);
    SQL
    connection.execute(sql) unless AiProviderQuotaStatus.available?
    AiProviderQuotaStatus.reset_column_information
  end

  test "組織管理者は利用枠の状況を参照できない" do
    actor = users(:one)
    actor.organization_memberships.first.update!(role: :organization_admin)
    sign_in_with_magic_link(actor)
    get PATH
    assert_response :forbidden
  end

  test "システム管理者は提供元ごとの使用量・上限・待機理由を参照でき、既知の項目だけが返る" do
    actor = users(:one)
    actor.update!(role: :system_admin)
    sign_in_with_magic_link(actor)

    get PATH
    assert_response :ok
    assert_equal [ [], true ], response.parsed_body.fetch("data").values_at("pools", "stale")

    report = {
      "observed_at" => "2026-12-15T01:00:00.000Z",
      "pools" => [
        { "provider" => "gemini", "quota_unit" => "devkit", "model" => "gemini-transcribe-1",
          "limits" => { "rpm" => 30, "tpm" => 100_000, "rpd" => 300, "monthly_usd" => 5 },
          "usage" => { "minute_requests" => 1, "minute_tokens" => 1234, "day_requests" => 300, "day_tokens" => 9000, "active" => 0 },
          "day" => "2026-12-14", "day_resets_at" => "2026-12-15T08:00:00.000Z",
          "waiting_reason" => "rpd", "available_at" => "2026-12-15T08:00:00.000Z", "api_key" => "secret" },
        { "provider" => "other", "model" => "x" }
      ],
      "workers_ai_neurons" => { "limit" => 10_000, "used" => 42, "day" => "2026-12-15", "resets_at" => "2026-12-16T00:00:00.000Z" }
    }
    AiProviderQuotaStatus.create!(id: 1, report: report, observed_at: Time.current, updated_at: Time.current)

    get PATH
    assert_response :ok
    data = response.parsed_body.fetch("data")
    assert_equal false, data.fetch("stale")
    pool = data.fetch("pools").sole
    assert_equal({ "rpm" => 30, "tpm" => 100_000, "rpd" => 300 }, pool.fetch("limits"))
    assert_equal [ "rpd", "2026-12-15T08:00:00Z" ], pool.values_at("waiting_reason", "available_at")
    assert_not response.body.include?("secret")
    assert_equal 42, data.dig("workers_ai_neurons", "used")

    travel 5.minutes do
      get PATH
      assert response.parsed_body.dig("data", "stale")
    end
  end
end
