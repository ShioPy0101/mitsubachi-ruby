require "test_helper"

class SystemAdminUploadMetricsTest < ActionDispatch::IntegrationTest
  setup do
    @admin = users(:one)
    @admin.update!(role: :system_admin)
    sign_in @admin
    create_metric(organization: organizations(:one), status: "completed", bytes: 100, files: 2, completed: 2, throughput: 10, elapsed: 100)
    create_metric(organization: organizations(:two), status: "completed_with_errors", bytes: 300, files: 3, completed: 2, failed: 1, throughput: 30, elapsed: 300)
  end

  test "system adminだけが全Organizationの一覧をページネーションできる" do
    get "/api/v1/system_admin/upload_metrics", params: { period: "24h", per_page: 1 }
    assert_response :ok
    assert_equal 1, response.parsed_body["data"].length
    assert_equal 2, response.parsed_body.dig("meta", "total_count")

    sign_in users(:two)
    get "/api/v1/system_admin/upload_metrics"
    assert_response :forbidden
  end

  test "summaryと一覧で同じOrganization条件を使いp50とp95を返す" do
    get "/api/v1/system_admin/upload_metrics/summary", params: { period: "24h", organization_id: organizations(:two).id }
    assert_response :ok
    data = response.parsed_body["data"]
    assert_equal 1, data["session_count"]
    assert_equal 300, data["total_bytes"]
    assert_equal 30, data["p50_throughput_bytes_per_second"]
    assert_equal 300, data["p95_elapsed_ms"]

    sign_in @admin
    get "/api/v1/system_admin/upload_metrics", params: { period: "24h", organization_id: organizations(:two).id }
    assert_response :ok
    assert_equal 1, response.parsed_body.dig("meta", "total_count")
  end

  test "MP3変換したセッションを除いて従来の実効速度を保ち、通信速度は計測したセッションだけで出す" do
    organization = organizations(:one)
    # 変換に 90 秒、送信に 2 秒。実効速度は変換の時間で大きく下がる。
    encoded = create_metric(organization: organization, status: "completed", bytes: 2_000, files: 1, completed: 1, throughput: 20,
      elapsed: 100_000, transfer: 2_000, encoding: 90_000)
    create_metric(organization: organization, status: "completed", bytes: 6_000, files: 1, completed: 1, throughput: 2_000,
      elapsed: 3_000, transfer: 2_000, encoding: 0)
    get "/api/v1/system_admin/upload_metrics/summary", params: { period: "24h", organization_id: organization.id }
    assert_response :ok
    data = response.parsed_body["data"]
    # 計測前の 10 と、変換していない 2,000 の中央値。
    assert_equal 1_005, data["p50_throughput_bytes_per_second"]
    assert_equal 1_005, data["average_throughput_bytes_per_second"]
    # 計測した 1,000 と 3,000 の中央値。
    assert_equal 2_000, data["p50_transfer_throughput_bytes_per_second"]
    assert_equal 1, data["encoded_sessions"]

    sign_in @admin
    get "/api/v1/system_admin/upload_metrics/timeseries", params: { period: "24h", organization_id: organization.id }
    assert_equal 1_005, response.parsed_body.dig("data", 0, "p50_throughput_bytes_per_second")

    sign_in @admin
    get "/api/v1/system_admin/upload_metrics/#{encoded.upload_session_id}"
    detail = response.parsed_body["data"]
    assert_equal [ 2_000, 90_000, 1_000, 20 ],
      detail.values_at("transfer_ms", "encoding_ms", "transfer_throughput_bytes_per_second", "effective_throughput_bytes_per_second")

    sign_in @admin
    get "/api/v1/system_admin/upload_metrics/summary", params: { period: "24h", organization_id: organizations(:two).id }
    assert_nil response.parsed_body.dig("data", "p50_transfer_throughput_bytes_per_second")
  end

  test "低スループットは、変換したセッションだけ通信速度で判定する" do
    metrics = {
      encoded_fast: { throughput: 20, transfer: 2_000, encoding: 90_000 },
      encoded_slow: { throughput: 20, transfer: 10_000, encoding: 90_000 },
      plain: { throughput: 20, transfer: 2_000, encoding: 0 },
      unmeasured: { throughput: 20 }
    }.transform_values do |values|
      create_metric(organization: organizations(:one), status: "completed", bytes: 2_000, files: 1, completed: 1, elapsed: 100_000, **values)
    end
    previous = ENV["UPLOAD_METRIC_LOW_THROUGHPUT_BPS"]
    ENV["UPLOAD_METRIC_LOW_THROUGHPUT_BPS"] = "500"
    flagged = metrics.transform_values do |metric|
      sign_in @admin
      get "/api/v1/system_admin/upload_metrics/#{metric.upload_session_id}"
      response.parsed_body.dig("data", "needs_review").include?("低スループット")
    end
    assert_equal({ encoded_fast: false, encoded_slow: true, plain: true, unmeasured: true }, flagged)
  ensure
    ENV["UPLOAD_METRIC_LOW_THROUGHPUT_BPS"] = previous
  end

  test "時系列と詳細にファイル名を含めない" do
    get "/api/v1/system_admin/upload_metrics/timeseries", params: { period: "24h" }
    assert_response :ok
    assert_equal 2, response.parsed_body.dig("data", 0, "session_count")

    metric = UploadMetric.first
    sign_in @admin
    get "/api/v1/system_admin/upload_metrics/#{metric.upload_session_id}"
    assert_response :ok
    refute_includes response.body, "filename"
    refute_includes response.body, "relative_path"
  end

  private

  def create_metric(organization:, status:, bytes:, files:, completed:, throughput:, elapsed:, failed: 0, transfer: nil, encoding: nil)
    UploadMetric.create!(upload_session_id: SecureRandom.uuid, organization: organization,
      user: organization.users.first || @admin, upload_kind: "multiple", status: status,
      started_at: 1.hour.ago, completed_at: Time.current, last_observed_at: Time.current,
      total_files: files, total_bytes: bytes, completed_files: completed,
      completed_bytes: bytes, failed_files: failed,
      effective_throughput_bytes_per_second: throughput, elapsed_ms: elapsed,
      transfer_ms: transfer, encoding_ms: encoding)
  end
end
