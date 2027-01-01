require "test_helper"

class AiUsagePoliciesApiTest < ActionDispatch::IntegrationTest
  setup do
    @path = "/api/v1/system_admin/ai_usage_policies"
    @admin = users(:two)
    @admin.update!(role: :system_admin)
  end

  test "システム管理者以外は利用できない" do
    sign_in_with_magic_link(users(:one))
    get @path
    assert_response :forbidden
    patch "#{@path}/assignments", params: { organization_ids: [ organizations(:one).id ], ai_usage_policy_id: ai_usage_policies(:browser).id }, as: :json
    assert_response :forbidden
    assert_equal ai_usage_policies(:disabled), organizations(:one).reload.ai_usage_policy
  end

  test "一覧は所属組織数と組織の所属を返す" do
    sign_in_with_magic_link(@admin)
    get @path
    assert_response :ok
    body = response.parsed_body
    disabled = body.fetch("data").find { |policy| policy.fetch("name") == "使用不可" }
    assert_equal 2, disabled.fetch("organization_count")
    assert body.fetch("data").find { |policy| policy.fetch("name") == "ブラウザ" }.fetch("default_policy")
    assert_equal [ ai_usage_policies(:disabled).id ], body.fetch("organizations").map { |row| row.fetch("ai_usage_policy_id") }.uniq
    assert body.fetch("maximums").key?("summary_daily_requests")
  end

  test "作成・編集・標準の指定・削除を監査ログに残す" do
    sign_in_with_magic_link(@admin)
    post @path, params: { name: "Whisper（上限あり）", ai_enabled: true, transcription_method: "whisper", cloud_correction: true,
      usage_limits_enabled: true, limits: { summary_daily_requests: 10, cloud_audio_daily_ms: 3_600_000 } }, as: :json
    assert_response :created
    created = response.parsed_body.fetch("data")
    assert_equal [ 10, 3_600_000, nil ], created.fetch("limits").values_at("summary_daily_requests", "cloud_audio_daily_ms", "summary_monthly_requests")
    policy = AiUsagePolicy.find(created.fetch("id"))

    patch "#{@path}/#{policy.id}", params: { usage_limits_enabled: false, lock_version: created.fetch("lock_version") }, as: :json
    assert_response :ok
    assert_not policy.reload.usage_limits_enabled
    assert_equal 10, policy.summary_daily_requests, "上限値は制限を無効にしても残す"

    patch "#{@path}/#{policy.id}", params: { name: "古い版からの更新", lock_version: created.fetch("lock_version") }, as: :json
    assert_response :conflict

    post "#{@path}/#{policy.id}/default", as: :json
    assert_response :ok
    assert_equal policy, AiUsagePolicy.default!
    delete "#{@path}/#{policy.id}"
    assert_response :unprocessable_content
    post "#{@path}/#{ai_usage_policies(:browser).id}/default", as: :json
    assert_response :ok
    delete "#{@path}/#{policy.id}"
    assert_response :no_content

    events = AiAuditEvent.where(operation: "ai_usage_policy").order(:id).pluck(:event)
    assert_equal %w[policy_created policy_updated policy_default_changed policy_default_changed policy_deleted], events
  end

  test "MP3強制変換はAI利用可否と独立した既定無効のポリシー" do
    sign_in_with_magic_link(@admin)
    policy = ai_usage_policies(:disabled)
    assert_not policy.force_mp3_uploads?
    patch "#{@path}/#{policy.id}", params: { force_mp3_uploads: true, lock_version: policy.lock_version }, as: :json
    assert_response :ok
    assert response.parsed_body.dig("data", "force_mp3_uploads")
    assert_not policy.reload.ai_enabled?
    assert_equal [ false, true ], AiAuditEvent.where(event: "policy_updated").last.details.dig("changes", "force_mp3_uploads")
    patch "#{@path}/#{policy.id}", params: { force_mp3_uploads: "true", lock_version: policy.lock_version }, as: :json
    assert_response :unprocessable_content
  end

  test "音声分割設定をポリシーで変更すると所属組織すべてに反映される" do
    sign_in_with_magic_link(@admin)
    policy = ai_usage_policies(:browser)
    organizations = [ organizations(:one), organizations(:two) ]
    organizations.each { |organization| organization.update!(ai_usage_policy: policy) }

    patch "#{@path}/#{policy.id}", params: { lock_version: policy.lock_version,
      audio_split_settings: { detection: "browser_vad", bitrate_kbps: 128, noise_db: -40 } }, as: :json
    assert_response :ok
    settings = response.parsed_body.dig("data", "audio_split_settings")
    assert_equal "browser_vad", settings.fetch("detection")
    assert_equal 128, settings.fetch("bitrate_kbps")
    assert_equal 500, settings.fetch("minimum_silence_ms")
    organizations.each do |organization|
      assert_equal settings, AiMaterials::ProcessingOptions.for(organization.reload).slice(*settings.keys)
    end

    patch "#{@path}/#{policy.id}", params: { lock_version: policy.reload.lock_version,
      audio_split_settings: { noise_db: -100 } }, as: :json
    assert_response :unprocessable_content
    assert_equal settings, policy.reload.audio_split_settings
  end

  test "固有名詞補正は既定で無効で、変更すると所属組織に反映され、監査ログに残る" do
    sign_in_with_magic_link(@admin)
    base = { name: "x", ai_enabled: true, transcription_method: "browser", cloud_correction: true }
    post @path, params: base, as: :json
    assert_response :created
    created = response.parsed_body.fetch("data")
    assert_equal false, created.fetch("proper_noun_correction")
    organizations(:one).update!(ai_usage_policy_id: created.fetch("id"))

    patch "#{@path}/#{created.fetch("id")}", params: { proper_noun_correction: true, lock_version: created.fetch("lock_version") }, as: :json
    assert_response :ok
    assert_equal true, response.parsed_body.dig("data", "proper_noun_correction")
    assert_equal true, AiMaterials::ProcessingOptions.for(organizations(:one).reload)["proper_noun_correction"]
    assert_equal [ false, true ], AiAuditEvent.where(event: "policy_updated").last.details.dig("changes", "proper_noun_correction")

    [ base.merge(name: "y", proper_noun_correction: "yes"), base.merge(name: "y", cloud_correction: false, proper_noun_correction: true) ].each do |body|
      post @path, params: body, as: :json
      assert_response :unprocessable_content
    end
  end

  test "自動タグ付与は既定で無効で、固有名詞補正と一緒にだけ有効にできる" do
    sign_in_with_magic_link(@admin)
    base = { name: "x", ai_enabled: true, transcription_method: "browser", cloud_correction: true }
    post @path, params: base.merge(auto_tagging: true), as: :json
    assert_response :unprocessable_content
    post @path, params: base, as: :json
    created = response.parsed_body.fetch("data")
    assert_equal false, created.fetch("auto_tagging")
    patch "#{@path}/#{created.fetch("id")}", params: { proper_noun_correction: true, auto_tagging: true, lock_version: created.fetch("lock_version") }, as: :json
    assert_response :ok
    assert_equal true, response.parsed_body.dig("data", "auto_tagging")
    assert_equal [ false, true ], AiAuditEvent.where(event: "policy_updated").last.details.dig("changes", "auto_tagging")
    # 固有名詞補正だけを切って、動かない自動タグ付与を有効のまま残せない。
    patch "#{@path}/#{created.fetch("id")}", params: { proper_noun_correction: false, lock_version: created.fetch("lock_version") + 1 }, as: :json
    assert_response :unprocessable_content
  end

  test "処理の入口と一括処理の設定を変更し、既定値と範囲を返す" do
    sign_in_with_magic_link(@admin)
    get @path
    body = response.parsed_body
    assert_equal AiUsagePolicy.batch_setting_defaults, body.fetch("batch_setting_defaults")
    assert_equal AiMaterials::BatchTranscription::MAXIMUM_MS, body.dig("batch_setting_ranges", "request_max_audio_ms", "maximum")

    base = { name: "試用", ai_enabled: true, transcription_method: "gemini", cloud_correction: true }
    post @path, params: base, as: :json
    assert_response :created
    created = response.parsed_body.fetch("data")
    assert_equal [ true, false ], created.values_at("drive_processing_enabled", "batch_processing_enabled")

    patch "#{@path}/#{created.fetch("id")}", params: { drive_processing_enabled: false, batch_processing_enabled: true, usage_limits_enabled: true,
      limits: { batch_daily_submission_limit: 3 }, batch_settings: { max_sources: 40, request_max_recordings: 30 }, lock_version: created.fetch("lock_version") }, as: :json
    assert_response :ok
    data = response.parsed_body.fetch("data")
    assert_equal [ false, true ], data.values_at("drive_processing_enabled", "batch_processing_enabled")
    assert_equal 3, data.dig("limits", "batch_daily_submission_limit")
    assert_equal AiUsagePolicy.batch_setting_defaults.merge("max_sources" => 40, "request_max_recordings" => 30), data.fetch("batch_settings")

    [ { batch_settings: { max_sources: 0 } }, { batch_settings: { max_sources: "5" } }, { batch_settings: { unknown: 1 } },
      { batch_processing_enabled: "yes" }, { limits: { batch_daily_submission_limit: -1 } } ].each do |input|
      patch "#{@path}/#{created.fetch("id")}", params: input.merge(lock_version: data.fetch("lock_version")), as: :json
      assert_response :unprocessable_content, input.inspect
    end
  end

  test "所属組織があるポリシーは削除できない" do
    sign_in_with_magic_link(@admin)
    delete "#{@path}/#{ai_usage_policies(:disabled).id}"
    assert_response :unprocessable_content
    assert_equal "組織が所属しているポリシーは削除できません。先に別のポリシーへ移してください", response.parsed_body.dig("error", "message")
    assert AiUsagePolicy.exists?(ai_usage_policies(:disabled).id)
  end

  test "保存できない理由は項目名を付けない日本語で返す" do
    sign_in_with_magic_link(@admin)
    base = { name: "x", ai_enabled: true, transcription_method: "browser", cloud_correction: false }
    {
      base.merge(name: "ブラウザ") => "同じ名前のポリシーがあります",
      base.merge(name: " ") => "名前を入力してください",
      base.merge(name: "あ" * 101) => "名前は100文字以内で入力してください",
      base.merge(transcription_method: "none", cloud_correction: true) => "クラウド補正・自動命名は、文字起こしなしでは使えません"
    }.each do |body, message|
      post @path, params: body, as: :json
      assert_response :unprocessable_content
      assert_equal message, response.parsed_body.dig("error", "message")
      assert_equal [ message ], response.parsed_body.dig("error", "details", "errors")
    end
  end

  test "入力の型と値を検査する" do
    sign_in_with_magic_link(@admin)
    base = { name: "x", ai_enabled: true, transcription_method: "browser", cloud_correction: false }
    [ base.merge(ai_enabled: "yes"), base.merge(transcription_method: "cloud"), base.merge(limits: { summary_daily_requests: -1 }),
      base.merge(limits: { unknown: 1 }), base.merge(transcription_method: "none", cloud_correction: true), base.merge(name: "ブラウザ") ].each do |body|
      assert_no_difference "AiUsagePolicy.count" do
        post @path, params: body, as: :json
        assert_response :unprocessable_content
      end
    end
  end

  test "複数の組織の所属をまとめて変え、組織ごとに監査ログを残す" do
    sign_in_with_magic_link(@admin)
    ids = [ organizations(:one).id, organizations(:two).id ]
    patch "#{@path}/assignments", params: { organization_ids: ids, ai_usage_policy_id: ai_usage_policies(:gemini).id }, as: :json
    assert_response :ok
    assert_equal [ ai_usage_policies(:gemini).id ], Organization.where(id: ids).distinct.pluck(:ai_usage_policy_id)
    events = AiAuditEvent.where(event: "policy_assigned").order(:organization_id)
    assert_equal ids.sort, events.pluck(:organization_id)
    assert_equal ai_usage_policies(:disabled).id, events.first.details.fetch("previous_policy_id")

    patch "#{@path}/assignments", params: { organization_ids: [ 0 ], ai_usage_policy_id: ai_usage_policies(:gemini).id }, as: :json
    assert_response :not_found
    patch "#{@path}/assignments", params: { organization_ids: [ "1" ], ai_usage_policy_id: ai_usage_policies(:gemini).id }, as: :json
    assert_response :unprocessable_content
  end
end
