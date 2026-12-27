require "test_helper"

class AiAudioSubmissionsTest < ActionDispatch::IntegrationTest
  setup do
    @actor = users(:one)
    @organization = organizations(:one)
    @membership = @actor.active_membership_for(@organization)
    @path = "/api/v1/organizations/#{@organization.id}/ai_audio_submissions"
    configure_ai!(@organization, { "enabled" => true, "transcription" => "cloud" }, provider: "gemini_transcribe").update!(batch_processing_enabled: true)
    @saved_paths = []
    sign_in_with_magic_link(@actor)
  end

  teardown { @saved_paths.each { |path| FileUtils.rm_f(path) } }

  test "別々のフォルダの素材を1回の一括処理として始め、開始時点の設定を残す" do
    folder = @organization.drive_items.create!(name: "録音", owner_user: @actor, item_type: :directory)
    sources = [ create_audio!, create_audio!(parent: folder) ]
    id = SecureRandom.uuid
    assert_difference -> { AiAudioSubmission.batch.count } => 1, -> { AiAudioJob.count } => 2 do
      start(sources, id: id)
      assert_response :accepted
    end
    data = response.parsed_body.fetch("data")
    assert_equal [ id, "batch", "preparing", 2 ], data.values_at("submission_id", "processing_mode", "state", "source_count")
    assert_equal [ "batch" ], data.fetch("jobs").pluck("processing_mode").uniq
    submission = AiAudioSubmission.find_by!(submission_id: id)
    assert_equal [ nil, folder.id ], submission.ai_audio_jobs.sort_by(&:source_id).map(&:destination_id)

    @organization.ai_usage_policy.update!(batch_request_max_recordings: 3, batch_processing_enabled: false)
    assert_equal AiUsagePolicy.batch_setting_defaults.fetch("request_max_recordings"), submission.reload.request_max_recordings

    # 入口を閉じても、始めた処理の進捗と履歴は読める。
    get "#{@path}/#{id}"
    assert_response :ok
    assert_equal 2, response.parsed_body.dig("data", "jobs").size
    start([ create_audio! ])
    assert_response :forbidden
  end

  test "同じ送信IDの再送は同じ処理を返して二重に数えず、違う内容や別の入口では拒む" do
    limit!(1)
    source = create_audio!
    id = SecureRandom.uuid
    start([ source ], id: id)
    assert_response :accepted
    assert_equal [ 1, 1, 0 ], response.parsed_body.fetch("usage").values_at("limit", "used", "remaining")
    assert_no_difference -> { AiAudioJob.count } do
      start([ source ], id: id)
      assert_response :accepted
      assert_equal 1, response.parsed_body.dig("usage", "used")
      start([ create_audio! ], id: id)
      assert_response :conflict
      post "/api/v1/organizations/#{@organization.id}/ai_audio_jobs", params: { source_ids: [ source.id ], submission_id: id }, as: :json
      assert_response :conflict
    end
  end

  test "開始時の指定とその時点のポリシーを残し、後でポリシーを変えても書き換えない" do
    start([ create_audio! ])
    assert_response :accepted
    submission = AiAudioSubmission.last
    sent = submission.requested_settings
    assert_equal [ true, nil, false, false ], sent.values_at("organize", "destination_id", "browser_vad_supplied", "start_paused")
    assert_equal submission.ai_audio_jobs.sole.processing_options.slice("folder_mode"), sent["settings"].slice("folder_mode")
    assert sent["settings"].key?("scope"), "写し（processing_options）には残らない指定も残す"
    policy = @organization.ai_usage_policy
    assert_equal [ policy.name, policy.cloud_correction, policy.audio_split_settings ], submission.policy_snapshot.values_at("name", "cloud_correction", "audio_split_settings")
    policy.update!(name: "変更後")
    assert_not_equal "変更後", submission.reload.policy_snapshot["name"]
  end

  test "上限はテナントで数え、0回と上限なしを区別し、受け付けなかった要求は数えない" do
    limit!(0)
    start([ create_audio! ])
    assert_response :too_many_requests
    assert_equal "batch_submission_limit", response.parsed_body.dig("error", "code")
    assert_equal 0, response.parsed_body.dig("error", "details", "limit")

    limit!(1)
    start([])
    assert_response :bad_request
    start([ create_audio! ], settings: { scope: "full", mode: "server", model: "auto", folder_mode: "none" })
    assert_response :unprocessable_content
    assert_equal 0, quota.usage[:used]

    other = users(:two).organization_memberships.find_or_create_by!(organization: @organization) { |membership| membership.assign_attributes(role: :member, status: :active) }
    AiAudioSubmission.create!(organization: @organization, organization_membership: other, submission_id: SecureRandom.uuid, processing_mode: "batch",
      started_at: Time.current, request_max_audio_ms: 1, request_max_recordings: 1, preparation_timeout_ms: 1)
    assert_no_difference -> { AiAudioSubmission.count } do
      start([ create_audio! ])
      assert_response :too_many_requests
    end

    limit!(nil)
    start([ create_audio! ])
    assert_response :accepted
    assert_nil response.parsed_body.dig("usage", "remaining")
    assert_equal 2, response.parsed_body.dig("usage", "used")
  end

  test "回数は UTC の日付で数え、利用量制限が無効なら上限を適用しない" do
    limit!(1)
    travel_to Time.utc(2026, 12, 26, 23, 59) do
      sign_in_with_magic_link(@actor)
      start([ create_audio! ])
      assert_response :accepted
      assert_equal "2026-12-27T00:00:00Z", response.parsed_body.dig("usage", "resets_at")
    end
    travel_to Time.utc(2026, 12, 27, 0, 0, 1) do
      assert_equal 1, quota.usage[:remaining]
    end
    travel_to Time.utc(2026, 12, 26, 23, 59, 30) do
      @organization.ai_usage_policy.update!(usage_limits_enabled: false)
      assert_nil AiMaterials::SubmissionQuota.new(@organization.reload).usage[:limit]
      assert_nothing_raised { quota.admit! }
    end
  end

  test "素材数の上限はポリシーで変わり、処理中の素材は二重に登録しない" do
    @organization.ai_usage_policy.update!(batch_max_sources: 1)
    sources = [ create_audio!, create_audio! ]
    start(sources)
    assert_response :bad_request
    @organization.ai_usage_policy.update!(batch_max_sources: 3)
    start(sources)
    assert_response :accepted
    start([ sources.first ])
    assert_response :conflict
    assert_equal "already_organizing", response.parsed_body.dig("error", "code")
    start([ create_audio!, create_audio! ])
    assert_response :too_many_requests
    assert_equal "too_many_audio_jobs", response.parsed_body.dig("error", "code")
    assert_equal 1, quota.usage[:used]
  end

  test "システム側の問題で全件失敗した一括処理は回数を返し、履歴は残す" do
    limit!(1)
    submission = started_submission!(2)
    first, second = submission.ai_audio_jobs.order(:id).to_a
    first.update!(state: "failed", error_code: "split_failed")
    assert_equal 1, quota.usage[:used], "残りの素材が動いている間は返さない"
    second.update!(state: "failed", error_code: "worker_timeout")
    assert_equal [ 0, 1 ], quota.usage.values_at(:used, :remaining)

    start([ create_audio! ])
    assert_response :accepted
    assert_equal 1, response.parsed_body.dig("usage", "used")
    get @path
    assert_includes response.parsed_body.fetch("data").pluck("submission_id", "state"), [ submission.submission_id, "failed" ]
  end

  test "返した回数が使われた後の再試行は受け付けず、空きがあれば1回だけ数え直す" do
    limit!(1)
    submission = started_submission!(2)
    submission.ai_audio_jobs.update_all(state: "failed", error_code: "split_failed")
    jobs = submission.ai_audio_jobs.order(:id).to_a
    start([ create_audio! ])
    assert_response :accepted
    path = ->(job) { "/api/v1/organizations/#{@organization.id}/ai_audio_jobs/#{job.id}/retry_split" }
    post path.call(jobs.first)
    assert_response :too_many_requests
    assert_equal "batch_submission_limit", response.parsed_body.dig("error", "code")
    assert_equal "failed", jobs.first.reload.state

    limit!(2)
    jobs.each do |job|
      post path.call(job)
      assert_response :accepted
      assert_equal "queued", job.reload.state
      assert_equal 2, quota.usage[:used], "同じ一括処理の再開は1回として数える"
    end
  end

  test "利用者に起因する失敗・取り消し・部分成功と、返還を始める前の一括処理は回数を返さない" do
    limit!(1)
    submission = started_submission!(2)
    first, second = submission.ai_audio_jobs.order(:id).to_a
    first.update!(state: "failed", error_code: "split_failed")
    %w[source_unavailable storage_limit_exceeded browser_vad_failed].each do |code|
      second.update!(state: "failed", error_code: code)
      assert_equal 1, quota.usage[:used], code
    end

    second.update!(state: "completed", error_code: nil)
    segments = Array.new(2) { |index| second.ai_audio_segments.create!(drive_item: second.source, position: index + 1, start_ms: index * 1000, end_ms: (index + 1) * 1000) }
    done, failed = segments.map { |segment| segment.create_ai_audio_analysis!(source_sha256: "a" * 64, transcription_state: "failed", error_code: "analysis_failed") }
    assert_equal 0, quota.usage[:used]
    [ AiMaterials::QuotaWaitCancel::CODE, "source_unavailable", "analysis_limit" ].each do |code|
      failed.update!(error_code: code)
      assert_equal 1, quota.usage[:used], code
    end
    failed.update!(error_code: "analysis_failed")

    done.update!(transcription_state: "succeeded", transcription: "東京", error_code: nil)
    assert_equal 1, quota.usage[:used], "素材の一部は成功している"
    done.update!(transcription_state: "failed", transcription: nil, error_code: "analysis_failed")
    batch = second.ai_audio_transcription_batches.create!(state: "running", duration_ms: 1000, parts: [], position: 1, available_at: Time.current)
    assert_equal 1, quota.usage[:used], "まだ終わっていない要求がある"
    batch.update!(state: "failed")
    assert_equal 0, quota.usage[:used]

    submission.update!(refund_on_failure: false)
    assert_equal 1, quota.usage[:used]
  end

  test "素材ごとの状態から全体の状態を求め、他のメンバーの履歴は返さない" do
    start([ create_audio!, create_audio! ])
    submission = AiAudioSubmission.batch.sole
    first, second = submission.ai_audio_jobs.order(:id).to_a
    states = -> { AiMaterials::SubmissionProgress.for([ submission ]).fetch(submission.id) }

    first.update!(state: "failed")
    assert_equal "preparing", states.call[:state]
    second.update!(state: "completed")
    assert_equal({ state: "completed_with_errors", source_count: 2, completed_count: 1, failed_count: 1 }, states.call)
    segment = second.ai_audio_segments.create!(drive_item: second.source, position: 1, start_ms: 0, end_ms: 1000)
    analysis = segment.create_ai_audio_analysis!(source_sha256: "a" * 64, transcription_state: "queued")
    assert_equal "processing", states.call[:state]
    analysis.update!(transcription_state: "failed", error_code: AiMaterials::QuotaWaitCancel::CODE)
    assert_equal "interrupted", states.call[:state]
    analysis.update!(error_code: "analysis_failed")
    assert_equal "failed", states.call[:state]

    get @path
    assert_response :ok
    assert_equal [ submission.submission_id ], response.parsed_body.fetch("data").pluck("submission_id")
    assert_nil response.parsed_body.dig("meta", "next_before")
    get "/api/v1/organizations/#{@organization.id}/ai_audio_jobs", params: { processing_mode: "drive" }
    assert_empty response.parsed_body.fetch("data")

    other = users(:two).organization_memberships.find_or_create_by!(organization: @organization) { |membership| membership.assign_attributes(role: :member, status: :active) }
    submission.ai_audio_jobs.update_all(organization_membership_id: other.id)
    submission.update!(organization_membership: other)
    get @path
    assert_empty response.parsed_body.fetch("data")
    get "#{@path}/#{submission.submission_id}"
    assert_response :not_found
    get "#{@path}/invalid"
    assert_response :not_found
  end

  test "生成した素材を元音声ごとに返し、改名・移動・ゴミ箱・完全削除・別の組織への移動を区別する" do
    start([ create_audio!, create_audio! ])
    submission = AiAudioSubmission.batch.sole
    first, second = submission.ai_audio_jobs.order(:id).to_a
    kept, trashed, purged, transferred = Array.new(4) { |index| generate!(first, index + 1) }
    other = generate!(second, 1)
    # 保存先に以前からあるファイルは、生成した素材ではない。
    create_audio!
    folder = @organization.drive_items.create!(name: "移動先", owner_user: @actor, item_type: :directory)
    kept.update!(name: "発車メロディ", parent: folder)
    trashed.update!(deleted_at: Time.current)
    purged.update!(deleted_at: Time.current, purged_at: Time.current, storage_key: nil, blob_path: nil)
    transferred.update_columns(organization_id: organizations(:two).id)

    get @path
    assert_equal [ 5 ], response.parsed_body.fetch("data").pluck("material_count")
    get "#{@path}/#{submission.submission_id}"
    assert_equal 5, response.parsed_body.dig("data", "material_count")
    assert_equal [ 4, 1 ], response.parsed_body.dig("data", "jobs").pluck("material_count")

    get materials_path(submission, first)
    assert_response :ok
    rows = response.parsed_body.fetch("data")
    assert_equal %w[available trashed deleted unavailable], rows.pluck("state")
    assert_equal [ kept.id, trashed.id, nil, nil ], rows.pluck("drive_item_id")
    assert_equal [ "発車メロディ.wav", trashed.filename, nil, nil ], rows.pluck("name")
    assert_equal [ 1000, 2000 ], rows.second.values_at("start_ms", "end_ms")
    assert_nil response.parsed_body.dig("meta", "next_after")
    # 復元すれば、同じ ID のまま再び開ける。
    trashed.update!(deleted_at: nil)
    get materials_path(submission, first)
    assert_equal [ "available", trashed.id ], response.parsed_body.fetch("data").second.values_at("state", "drive_item_id")
    get materials_path(submission, second)
    assert_equal [ other.id ], response.parsed_body.fetch("data").pluck("drive_item_id")
  end

  test "命名のみの処理は元ファイルを素材に数えない" do
    start([ create_audio! ])
    submission = AiAudioSubmission.batch.sole
    job = submission.ai_audio_jobs.sole
    job.update!(processing_options: job.processing_options.merge("naming_only" => true))
    job.ai_audio_segments.create!(drive_item: job.source, position: 1, start_ms: 0, end_ms: 1000)

    get @path
    assert_equal [ 0 ], response.parsed_body.fetch("data").pluck("material_count")
    get "#{@path}/#{submission.submission_id}"
    assert_equal [ 0 ], response.parsed_body.dig("data", "jobs").pluck("material_count")
    get materials_path(submission, job)
    assert_empty response.parsed_body.fetch("data")
  end

  test "素材の一覧を続きから読み、不正な位置を拒む" do
    start([ create_audio! ])
    submission = AiAudioSubmission.batch.sole
    job = submission.ai_audio_jobs.sole
    item = create_audio!
    size = AiMaterials::SubmissionMaterials::PAGE_SIZE
    (size + 1).times { |index| job.ai_audio_segments.create!(drive_item: item, position: index + 1, start_ms: index, end_ms: index + 1) }

    get materials_path(submission, job)
    assert_equal size, response.parsed_body.fetch("data").size
    assert_equal size, response.parsed_body.dig("meta", "next_after")
    get materials_path(submission, job, after: size)
    assert_equal [ size + 1 ], response.parsed_body.fetch("data").pluck("position")
    assert_nil response.parsed_body.dig("meta", "next_after")
    [ -1, "x", 2**31 ].each do |after|
      get materials_path(submission, job, after: after)
      assert_response :bad_request
    end
  end

  test "素材の一覧は本人の submission のジョブだけに限り、AI の利用を止めた組織では拒む" do
    start([ create_audio! ])
    submission = AiAudioSubmission.batch.sole
    job = submission.ai_audio_jobs.sole
    generate!(job, 1)
    start([ create_audio! ])
    another = AiAudioSubmission.batch.order(:id).last
    get materials_path(another, job)
    assert_response :not_found
    get "#{@path}/#{submission.submission_id}/materials"
    assert_response :not_found
    get materials_path(submission, job).sub("organizations/#{@organization.id}/", "organizations/#{organizations(:two).id}/")
    assert_includes [ 403, 404 ], response.status
    assert_not_includes response.body, "drive_item_id"

    @organization.reload.ai_usage_policy.update!(ai_enabled: false)
    get materials_path(submission, job)
    assert_response :forbidden
    @organization.ai_usage_policy.update!(ai_enabled: true)

    member = users(:two).organization_memberships.find_or_create_by!(organization: @organization) { |membership| membership.assign_attributes(role: :member, status: :active) }
    submission.ai_audio_jobs.update_all(organization_membership_id: member.id)
    submission.update!(organization_membership: member)
    get materials_path(submission, job)
    assert_response :not_found
  end

  test "別の組織の submission にはジョブを結びつけられない" do
    start([ create_audio! ])
    job = AiAudioJob.last
    foreign = AiAudioSubmission.create!(organization: organizations(:two), organization_membership: @membership, submission_id: SecureRandom.uuid,
      processing_mode: "drive", started_at: Time.current)
    assert_raises(ActiveRecord::InvalidForeignKey) do
      AiAudioJob.transaction(requires_new: true) { job.update_columns(ai_audio_submission_id: foreign.id) }
    end
  end

  private

  def started_submission!(count)
    start(Array.new(count) { create_audio! })
    assert_response :accepted
    AiAudioSubmission.batch.order(:id).last
  end

  def materials_path(submission, job, **query)
    "#{@path}/#{submission.submission_id}/materials?#{{ job_id: job.id, **query }.to_query}"
  end

  def generate!(job, position)
    create_audio!.tap do |item|
      job.ai_audio_segments.create!(drive_item: item, position: position, start_ms: (position - 1) * 1000, end_ms: position * 1000)
    end
  end

  def start(sources, id: SecureRandom.uuid, settings: { scope: "transcription", mode: "server", model: "auto", folder_mode: "none" })
    post @path, params: { source_ids: sources.map(&:id), submission_id: id, settings: settings }, as: :json
  end

  def limit!(value)
    @organization.reload.ai_usage_policy.update!(usage_limits_enabled: true, batch_daily_submission_limit: value)
  end

  def quota
    AiMaterials::SubmissionQuota.new(@organization.reload)
  end

  def create_audio!(parent: nil)
    content = "RIFF" + [ 196 ].pack("V") + "WAVEfmt " + [ 16, 1, 1, 8000, 16000, 2, 16 ].pack("VvvVVvv") + "data" + [ 160 ].pack("V") + "\0" * 160
    file = @organization.drive_items.create!(name: SecureRandom.hex(8), owner_user: @actor, item_type: :file, parent: parent,
      extension: "wav", storage_key: "#{SecureRandom.uuid}.wav", content_type: "audio/wav", file_hash: Digest::SHA256.hexdigest(content))
    path = file.absolute_storage_path
    FileUtils.mkdir_p(path.dirname)
    path.binwrite(content)
    @saved_paths << path
    file
  end
end
