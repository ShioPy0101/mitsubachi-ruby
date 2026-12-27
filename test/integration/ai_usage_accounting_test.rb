require "test_helper"

class AiUsageAccountingTest < ActionDispatch::IntegrationTest
  setup do
    @organization = organizations(:one)
    @actor = users(:one)
    @membership = @actor.active_membership_for(@organization)
    configure_ai!(@organization, { "enabled" => true, "transcription" => "browser", "gemini" => true })
    @budget = AiMaterials::UsageBudget.new
  end

  test "失敗した処理は送信の実績を残したまま数えず、再試行で同じ素材を1回だけ数える" do
    analysis = create_analysis!
    failed = reserve!(analysis)
    assert_equal 1, summary_total, "処理中は予約として数える"
    failed.update!(state: "unknown")
    assert_equal 0, summary_total
    assert AiAudioAnalysisUsage.exists?(failed.id)
    # 試行の回数の上限は、返還した失敗も含めて数え続ける。
    assert_equal 1, analysis.ai_audio_analysis_usages.where.not(state: "released").count

    reserve!(analysis).update!(state: "consumed")
    assert_equal 1, summary_total
  end

  test "返還を始める前の失敗は、その後の試行が失敗しても数え続ける" do
    analysis = create_analysis!
    reserve!(analysis).update!(state: "unknown", refund_on_failure: false)
    later = reserve!(analysis)
    assert_equal 1, summary_total
    later.update!(state: "unknown")
    assert_equal 1, summary_total, "返還した試行で、過去に数えた利用量を消さない"
  end

  test "返還しない失敗は、同じ素材の後の試行があれば数えず、後の試行を解放するとまた数える" do
    analysis = create_analysis!
    first = reserve!(analysis)
    first.update!(state: "unknown", refund_on_failure: false)
    assert_equal 1, summary_total

    second = reserve!(analysis)
    assert_equal 1, summary_total, "再試行で同じ素材を二重に数えない"
    second.update!(state: "consumed")
    assert_equal 1, summary_total

    third = reserve!(analysis)
    third.update!(state: "released")
    assert_equal 1, summary_total, "解放した試行は数えず、確定済みを数える"

    retried = create_analysis!
    failed = reserve!(retried)
    failed.update!(state: "unknown", refund_on_failure: false)
    reserve!(retried).update!(state: "released")
    assert_equal 2, summary_total, "後の試行が送られずに解放されたら、前の unknown をまた数える"
    # 試行の回数の上限は、数えなくなった unknown も含めて数え続ける。
    assert_equal 1, retried.ai_audio_analysis_usages.where(operation: "summary").where.not(state: "released").count
  end

  test "同じ素材の予約が残っていれば、新しく予約しない" do
    analysis = create_analysis!
    first = reserve!(analysis)
    assert_equal first, reserve!(analysis)
    assert_equal 1, analysis.ai_audio_analysis_usages.count
  end

  test "上限のある組織だけを組織ごとの鍵で排他し、無制限の組織は排他も集計もしない" do
    analysis = create_analysis!
    AiUsagePolicy.transaction do
      reserve!(analysis)
      assert_empty advisory_locks, "無制限のポリシーでは鍵を取らない"
    end

    configure_ai!(@organization, summary_daily_requests: 10)
    AiUsagePolicy.transaction do
      reserve!(create_analysis!)
      assert_equal [ [ AiMaterials::UsageBudget::LOCK_NAMESPACE, @organization.id ] ], advisory_locks
    end
  end

  test "上限を緩めると、テナントの利用枠で待っている処理だけをすぐ再評価する" do
    configure_ai!(@organization, summary_daily_requests: 1)
    later = 1.day.from_now
    tenant = create_analysis!
    tenant.update!(summary_state: "queued", error_code: "quota_waiting", available_at: later, allocation_wait: true)
    provider = create_analysis!
    provider.update!(summary_state: "queued", error_code: "quota_waiting", available_at: later, allocation_wait: false)
    job = tenant.ai_audio_segment.ai_audio_job
    tenant_batch = create_batch!(job, allocation_wait: true, available_at: later)
    provider_batch = create_batch!(job, allocation_wait: false, available_at: later)
    policy = @organization.ai_usage_policy
    admin = users(:two)
    admin.update!(role: :system_admin)
    sign_in_with_magic_link(admin)
    path = "/api/v1/system_admin/ai_usage_policies/#{policy.id}"

    patch path, params: { limits: { summary_daily_requests: 0 }, lock_version: policy.reload.lock_version }, as: :json
    assert_response :ok
    assert_in_delta later, tenant.reload.available_at, 1, "厳しくしたときは待機を動かさない"

    freeze_time do
      patch path, params: { limits: { summary_daily_requests: 5 }, lock_version: policy.reload.lock_version }, as: :json
      assert_response :ok
      assert_equal Time.current, tenant.reload.available_at
      assert_equal Time.current, tenant_batch.reload.available_at
    end
    assert_in_delta later, provider.reload.available_at, 1, "提供元の利用枠による待機には触れない"
    assert_in_delta later, provider_batch.reload.available_at, 1
    event = AiAuditEvent.where(event: "policy_updated").order(:id).last
    assert_equal({ "analyses" => 1, "batches" => 1, "reviews" => 0 }, event.details.fetch("woken"))
  end

  test "テナントの利用枠で待つときは、その理由を残す" do
    configure_ai!(@organization, summary_daily_requests: 1)
    reserve!(create_analysis!)
    waiting = create_analysis!
    waiting.with_lock { AiMaterials::SegmentAnalyses.new.send(:enqueue_locked!, waiting, "summary") }
    assert_equal [ "quota_waiting", true ], waiting.reload.values_at(:error_code, :allocation_wait)
  end

  test "組織詳細の利用実績は、上限の判定と同じ数え方で返す" do
    analysis = create_analysis!
    reserve!(analysis).update!(state: "unknown", refund_on_failure: false)
    reserve!(analysis)
    reserve!(create_analysis!).update!(state: "unknown")
    admin = users(:two)
    admin.update!(role: :system_admin)
    sign_in_with_magic_link(admin)
    get "/api/v1/system_admin/organizations/#{@organization.id}/ai_audio_settings"
    assert_response :ok
    usage = response.parsed_body.dig("data", "usage")
    assert_equal [ 1, 1, 0 ], usage.values_at("summary_daily_requests", "summary_monthly_requests", "cloud_audio_daily_ms")
  end

  private

  def reserve!(analysis)
    analysis.with_lock { @budget.reserve!(analysis, "summary") }
  end

  def summary_total
    AiAudioAnalysisUsage.period_totals(@organization.id, "summary", :request_count, { month: 1.month.ago }).fetch(:month)
  end

  def advisory_locks
    AiAudioAnalysisUsage.connection.select_rows(<<~SQL).map { |row| row.map(&:to_i) }
      SELECT classid, objid FROM pg_locks WHERE locktype = 'advisory' AND pid = pg_backend_pid() ORDER BY objid
    SQL
  end

  def create_analysis!
    source = @organization.drive_items.create!(name: SecureRandom.hex(4), owner_user: @actor, item_type: :file,
      extension: "wav", storage_key: "#{SecureRandom.uuid}.wav", content_type: "audio/wav")
    folder = @organization.drive_items.create!(name: SecureRandom.hex(4), owner_user: @actor, item_type: :directory)
    item = @organization.drive_items.create!(name: SecureRandom.hex(4), owner_user: @actor, item_type: :file, parent: folder,
      extension: "mp3", storage_key: "#{SecureRandom.uuid}.mp3", content_type: "audio/mpeg", file_hash: "b" * 64)
    job = AiAudioJob.create!(organization: @organization, organization_membership: @membership, source: source,
      output_folder: folder, submission_id: SecureRandom.uuid, state: "completed",
      processing_options: AiMaterials::ProcessingOptions.for(@organization))
    segment = job.ai_audio_segments.create!(drive_item: item, position: job.ai_audio_segments.count + 1, start_ms: 0, end_ms: 1000)
    segment.create_ai_audio_analysis!(source_sha256: "b" * 64, transcription: "原文", transcription_state: "succeeded",
      transcription_method: "browser")
  end

  def create_batch!(job, allocation_wait:, available_at:)
    AiAudioTranscriptionBatch.create!(ai_audio_job: job, state: "quota_waiting", available_at: available_at, duration_ms: 1000,
      parts: [], position: AiAudioTranscriptionBatch.where(ai_audio_job: job).count + 1, allocation_wait: allocation_wait)
  end
end
