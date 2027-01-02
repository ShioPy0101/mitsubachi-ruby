require "test_helper"

# 組織の AI 処理の結果と履歴を、だれが閲覧でき、だれが操作できるか。
class AiTenantAccessTest < ActionDispatch::IntegrationTest
  setup do
    @owner = users(:one)
    @organization = organizations(:one)
    @membership = @owner.active_membership_for(@organization)
    configure_ai!(@organization, { "enabled" => true, "transcription" => "cloud" }, provider: "gemini_transcribe")
      .update!(batch_processing_enabled: true)
    @base = "/api/v1/organizations/#{@organization.id}"
    @source = create_audio("元音声")
    @material = create_audio("素材1")
    @submission, @job = create_batch(@membership, @source)
    segment = @job.ai_audio_segments.create!(drive_item: @material, position: 1, start_ms: 60_000, end_ms: 90_000)
    analysis = segment.create_ai_audio_analysis!(source_sha256: "a" * 64, transcription_state: "succeeded", transcription: "次は渋谷です。",
      transcription_segments: [ { "start" => 5, "end" => 7, "text" => "次は渋谷です。" } ])
    AiMaterials::TranscriptWords.store_material!(analysis)
    AiMaterials::TranscriptSentences.rebuild!(@job)
    @sentence = @job.ai_audio_transcript_sentences.sole
    @admin = users(:two)
  end

  test "所属の無いシステム管理者は、他のメンバーの結果と履歴をすべて閲覧できる" do
    sign_in_system_admin

    assert_no_difference [ "OrganizationMembership.count", "AiAudioJob.count", "AiAuditEvent.count" ] do
      view_paths.each do |path|
        get path
        assert_response :ok, path
      end
    end
    get "#{@base}/drive_items/#{@material.id}/ai_analysis"
    assert_equal [ "次は渋谷です。" ], response.parsed_body.dig("data", "sentences").pluck("text")
    get revisions_path
    assert_equal "次は渋谷です。", response.parsed_body.dig("data", "raw_text")

    origin = { "started_by" => { "id" => @owner.id, "name" => "User One" }, "operable" => false }
    get "#{@base}/ai_audio_submissions"
    listed = response.parsed_body.fetch("data").sole
    assert_equal [ @submission.submission_id, 1 ], listed.values_at("submission_id", "material_count")
    assert_equal origin, listed.slice(*origin.keys)
    get "#{@base}/ai_audio_submissions/#{@submission.id}"
    assert_equal origin, response.parsed_body.dig("data", "jobs", 0).slice(*origin.keys)
    get "#{@base}/ai_audio_submissions/#{@submission.id}/materials", params: { job_id: @job.id }
    assert_equal [ @material.id ], response.parsed_body.fetch("data").pluck("drive_item_id")
    get "#{@base}/ai_audio_jobs/#{@job.id}/analyses"
    assert_equal [ false ], response.parsed_body.fetch("available").values.uniq
  end

  test "閲覧できる設定を返しても、所属の無いシステム管理者には操作の設定を渡さない" do
    sign_in_system_admin
    get "#{@base}/audio_preferences"
    assert_equal({ "enabled" => true, "can_operate" => false, "operation_blockers" => [ "not_member" ], "audio_only_uploads" => false, "audio_organizing" => nil,
      "processing_modes" => { "drive" => false, "batch" => false }, "batch_max_sources" => nil, "limits" => nil,
      "naming_examples" => nil, "can_manage" => false, "offline_transcripts" => false },
      response.parsed_body.fetch("data"))

    join(@admin)
    get "#{@base}/audio_preferences"
    assert_equal [ true, true, true ], response.parsed_body.fetch("data").values_at("enabled", "can_operate", "audio_organizing").map(&:present?)
    assert_empty response.parsed_body.dig("data", "operation_blockers")
  end

  test "所属の無いシステム管理者は、閲覧できる処理でも開始・再試行・編集をできない" do
    @job.update!(state: "failed", error_code: "split_failed")
    sign_in_system_admin
    before = @job.reload.attributes

    assert_no_difference [ "AiAudioJob.count", "AiAudioSubmission.count", "AiAudioTranscriptRevision.count",
                           "DriveItem.count", "AiAuditEvent.count", "OrganizationMembership.count" ] do
      operations.each do |path, body|
        post path, params: body, as: :json
        assert_response :forbidden, path
      end
    end
    assert_equal before, @job.reload.attributes
  end

  test "所属の停止されたシステム管理者は、所属が無い場合と同じく閲覧だけができる" do
    join(@admin, status: :suspended, role: :organization_admin)
    sign_in_system_admin
    get revisions_path
    assert_response :ok
    post revisions_path, params: { text: "修正", base_revision: 0 }, as: :json
    assert_response :forbidden
  end

  test "所属するシステム管理者は全員の処理を閲覧でき、操作は本人の処理に限る" do
    own_submission, own = create_batch(join(@admin), create_audio("本人の音声"))
    own.update!(state: "failed", error_code: "split_failed")
    @job.update!(state: "failed", error_code: "split_failed")
    sign_in_system_admin

    get "#{@base}/ai_audio_submissions"
    assert_equal [ [ own_submission.submission_id, true ], [ @submission.submission_id, false ] ],
      response.parsed_body.fetch("data").map { |row| row.values_at("submission_id", "operable") }
    # 進捗の表示と再開に使う既定の一覧には、他のメンバーのジョブを混ぜない。
    get "#{@base}/ai_audio_jobs"
    assert_equal [ own.id ], response.parsed_body.fetch("data").pluck("id")
    get "#{@base}/ai_audio_jobs", params: { scope: "organization" }
    assert_equal [ [ own.id, true ], [ @job.id, false ] ], response.parsed_body.fetch("data").map { |row| row.values_at("id", "operable") }

    post "#{@base}/ai_audio_jobs/#{@job.id}/retry_split", as: :json
    assert_response :not_found
    assert @job.reload.state_failed?
    post "#{@base}/ai_audio_jobs/#{own.id}/retry_split", as: :json
    assert_response :accepted
    assert_equal [ @admin.id, own.id ], AiAuditEvent.last.values_at(:actor_user_id, :audio_job_id)
  end

  test "一般メンバーと組織管理者は、本人の処理だけを従来どおり閲覧・操作できる" do
    membership = join(@admin)
    sign_in_with_magic_link(@admin)
    %i[member organization_admin].each do |role|
      membership.update!(role: role)
      get "#{@base}/ai_audio_submissions"
      assert_empty response.parsed_body.fetch("data"), role
      get "#{@base}/ai_audio_jobs", params: { scope: "organization" }
      assert_empty response.parsed_body.fetch("data"), role
      [ "ai_audio_submissions/#{@submission.id}", "ai_audio_submissions/#{@submission.id}/materials?job_id=#{@job.id}",
        "ai_audio_submissions/#{@submission.submission_id}",
        "ai_audio_jobs/#{@job.id}", "ai_audio_jobs/#{@job.id}/analyses" ].each do |path|
        get "#{@base}/#{path}"
        assert_response :not_found, "#{role} #{path}"
      end
      get revisions_path
      assert_response :ok
      assert_not response.parsed_body.fetch("data").key?("raw_text")
    end
    post revisions_path, params: { text: "次は恵比寿です。", base_revision: 0 }, as: :json
    assert_response :created

    reset!
    sign_in_with_magic_link(@owner)
    get "#{@base}/ai_audio_submissions"
    row = response.parsed_body.fetch("data").sole
    assert_equal @submission.submission_id, row.fetch("submission_id")
    # 本人の処理だけの応答には、始めた人の項目を足さない。
    assert_empty row.keys & %w[started_by operable]
  end

  test "未所属・所属の停止・システム管理者権限の剥奪・アカウントの停止では閲覧できない" do
    sign_in_with_magic_link(@admin)
    assert_views :not_found
    membership = join(@admin)
    membership.update!(status: :suspended)
    assert_views :not_found

    # 同じセッションのまま権限を変えても、次の応答から反映される。
    @admin.update!(role: :system_admin)
    assert_views :ok
    @admin.update!(role: :member)
    assert_views :not_found
    @admin.update!(role: :system_admin, suspended_at: Time.current)
    assert_views :unauthorized
  end

  test "AI の利用を止めた組織でも、システム管理者は所属によらず結果と履歴を閲覧でき、操作はできない" do
    @organization.ai_usage_policy.update!(ai_enabled: false)
    sign_in_system_admin
    [ [ "ai_disabled", "not_member" ], [ "ai_disabled" ] ].each do |blockers|
      assert_views :ok
      get "#{@base}/audio_preferences"
      data = response.parsed_body.fetch("data")
      assert_equal [ true, false, blockers, nil ], data.values_at("enabled", "can_operate", "operation_blockers", "audio_organizing")
      assert_equal [ false ], data.fetch("processing_modes").values.uniq
      get "#{@base}/ai_audio_submissions"
      assert_equal [ [ @submission.id, false ] ], response.parsed_body.fetch("data").map { |row| row.values_at("id", "operable") }
      assert_no_difference [ "AiAudioJob.count", "AiAudioSubmission.count", "AiAudioTranscriptRevision.count", "DriveItem.count", "AiAuditEvent.count" ] do
        operations.each do |path, body|
          post path, params: body, as: :json
          assert_response :forbidden, path
        end
      end
      # 2回目は、有効な所属のあるシステム管理者として確かめる。
      join(@admin) unless @admin.active_membership_for(@organization)
    end
  end

  test "AI の利用を止めた組織では、一般メンバーと組織管理者は従来どおり閲覧できない" do
    @organization.ai_usage_policy.update!(ai_enabled: false)
    sign_in_with_magic_link(@owner)
    %i[member organization_admin].each do |role|
      @membership.update!(role: role)
      assert_views :forbidden
      get "#{@base}/audio_preferences"
      assert_equal [ false, false, [ "ai_disabled" ] ], response.parsed_body.fetch("data").values_at("enabled", "can_operate", "operation_blockers")
    end
    @organization.ai_usage_policy.update!(ai_enabled: true)
    assert_views :ok
  end

  test "別のメンバーが同じ送信IDで始めた処理を、一覧・詳細・素材・ジョブで取り違えない" do
    other_source = create_audio("別のメンバーの音声")
    other_material = create_audio("別のメンバーの素材")
    other_membership = join(User.create!(organization: @organization, email: "another@example.com", password: SecureRandom.hex(16)))
    same, same_job = create_batch(other_membership, other_source, submission_id: @submission.submission_id)
    same_job.ai_audio_segments.create!(drive_item: other_material, position: 1, start_ms: 0, end_ms: 1000)
    expected = { @submission.id => [ @job.id, @material.id ], same.id => [ same_job.id, other_material.id ] }

    sign_in_system_admin
    get "#{@base}/ai_audio_submissions"
    rows = response.parsed_body.fetch("data")
    assert_equal expected.keys.sort.reverse, rows.pluck("id")
    assert_equal 1, rows.pluck("submission_id").uniq.size
    expected.each do |id, (job_id, item_id)|
      get "#{@base}/ai_audio_submissions/#{id}"
      assert_equal [ id, [ job_id ] ], [ response.parsed_body.dig("data", "id"), response.parsed_body.dig("data", "jobs").pluck("id") ]
      get "#{@base}/ai_audio_submissions/#{id}/materials", params: { job_id: job_id }
      assert_equal [ item_id ], response.parsed_body.fetch("data").pluck("drive_item_id")
      get "#{@base}/ai_audio_submissions/#{id}/materials", params: { job_id: (expected.values.map(&:first) - [ job_id ]).sole }
      assert_response :not_found
    end
    # 送信IDでは1つに決まらないので、どちらかを選んで返すことも、2人のジョブを混ぜることもしない。
    get "#{@base}/ai_audio_submissions/#{@submission.submission_id}"
    assert_response :not_found
    get "#{@base}/ai_audio_jobs", params: { scope: "organization", submission_id: @submission.submission_id }
    assert_empty response.parsed_body.fetch("data")

    # 始めた本人は、更新前の画面が使う送信IDでも、自分の処理だけを開ける。
    reset!
    sign_in_with_magic_link(@owner)
    [ @submission.id, @submission.submission_id ].each do |id|
      get "#{@base}/ai_audio_submissions/#{id}"
      assert_equal @submission.id, response.parsed_body.dig("data", "id")
    end
    get "#{@base}/ai_audio_submissions/#{same.id}"
    assert_response :not_found
    [ "0", "-1", "1x", "9" * 30 ].each do |id|
      get "#{@base}/ai_audio_submissions/#{id}"
      assert_response :not_found, id
    end
  end

  test "選んだ組織の外の処理は、システム管理者にも返さない" do
    other = organizations(:two)
    configure_ai!(other, { "enabled" => true })
    sign_in_system_admin
    other_base = "/api/v1/organizations/#{other.id}"
    %w[ai_audio_submissions ai_audio_jobs ai_audio_jobs?scope=organization].each do |path|
      get "#{other_base}/#{path}"
      assert_response :ok
      assert_empty response.parsed_body.fetch("data"), path
    end
    view_paths.reject { |path| path.match?(/ai_audio_(submissions|jobs)\z|transcript_search/) }.each do |path|
      get path.sub(@base, other_base)
      assert_response :not_found, path
    end
  end

  test "全員のジョブの履歴を新しい順に続きまで読み、不正な位置を拒む" do
    size = AiAudioHistoryAccess::HISTORY_PER_PAGE
    jobs = Array.new(size) do
      AiAudioJob.create!(organization: @organization, organization_membership: @membership, source: @source, submission_id: SecureRandom.uuid, state: "completed")
    end
    sign_in_system_admin
    get "#{@base}/ai_audio_jobs"
    assert_equal jobs.map(&:id).reverse, response.parsed_body.fetch("data").pluck("id")
    assert response.parsed_body.dig("data", 0, "started_at").present?
    get "#{@base}/ai_audio_jobs", params: { before: response.parsed_body.dig("meta", "next_before") }
    assert_equal [ [ @job.id ], nil ], [ response.parsed_body.fetch("data").pluck("id"), response.parsed_body.dig("meta", "next_before") ]
    get "#{@base}/ai_audio_jobs", params: { processing_mode: "batch" }
    assert_equal [ @job.id ], response.parsed_body.fetch("data").pluck("id")
    get "#{@base}/ai_audio_jobs", params: { before: "x" }
    assert_response :bad_request
  end

  test "所属の無いシステム管理者のファイルアクセスは本人として記録し、組織の管理者には見せない" do
    content = "%PDF-1.4\n"
    item = @organization.drive_items.create!(name: "資料", owner_user: @owner, item_type: :file, extension: "pdf", content_type: "application/pdf",
      storage_key: "#{SecureRandom.uuid}.pdf", file_hash: Digest::SHA256.hexdigest(content), file_size: content.bytesize)
    path = item.absolute_storage_path
    FileUtils.mkdir_p(path.dirname)
    path.binwrite(content)
    sign_in_system_admin
    get "#{@base}/drive_items/#{item.id}/preview"
    assert_response :ok
    log = DriveItemAccessLog.where(drive_item: item).sole
    assert_equal [ @admin.id, @organization.id, true ], [ log.user_id, log.organization_id, log.actor_system_admin ]

    @membership.update!(role: :organization_admin)
    reset!
    sign_in_with_magic_link(@owner)
    get "/api/v1/organization_management/organizations/#{@organization.id}/drive_item_access_logs"
    assert_response :ok
    assert_not_includes response.parsed_body.fetch("data").pluck("id"), log.id
  ensure
    FileUtils.rm_f(path) if path
  end

  private

  def sign_in_system_admin
    @admin.update!(role: :system_admin)
    sign_in_with_magic_link(@admin)
  end

  def join(user, status: :active, role: :member)
    user.organization_memberships.create!(organization: @organization, status: status, role: role)
  end

  def revisions_path
    "#{@base}/drive_items/#{@source.id}/audio_transcripts/#{@job.id}/sentences/#{@sentence.id}/revisions"
  end

  def view_paths
    [
      "drive_items/transcript_search?#{{ q: "渋谷", scope: "organization" }.to_query}", "drive_items/#{@material.id}/transcript_matches?#{{ q: "渋谷" }.to_query}",
      "drive_items/#{@material.id}/ai_analysis", "drive_items/#{@source.id}/audio_transcripts",
      "drive_items/#{@source.id}/audio_transcripts/#{@job.id}/spans?view=materials",
      "ai_audio_submissions", "ai_audio_submissions/#{@submission.id}",
      "ai_audio_submissions/#{@submission.id}/materials?job_id=#{@job.id}",
      "ai_audio_jobs", "ai_audio_jobs/#{@job.id}", "ai_audio_jobs/#{@job.id}/analyses"
    ].map { |path| "#{@base}/#{path}" } << revisions_path
  end

  def assert_views(status)
    view_paths.each do |path|
      get path
      assert_response status, path
    end
  end

  def operations
    settings = { scope: "transcription", mode: "server", model: "auto", folder_mode: "none" }
    start = { source_ids: [ @source.id ], submission_id: SecureRandom.uuid, settings: settings }
    member_operations = %w[retry_split retry_transcription retry_collection_review cancel_quota_wait complete_browser_vad]
      .map { |action| [ "#{@base}/ai_audio_jobs/#{@job.id}/#{action}", {} ] }
    member_operations + [
      [ "#{@base}/ai_audio_jobs", start.merge(organize: true) ],
      [ "#{@base}/ai_audio_submissions", start ],
      [ "#{@base}/ai_audio_uploads", {} ],
      [ "#{@base}/ai_audio_jobs/#{@job.id}/browser_run", { transition: "resume", browser_lease: SecureRandom.uuid } ],
      [ "#{@base}/ai_audio_jobs/#{@job.id}/analyses", { segment_id: @job.ai_audio_segments.sole.id, operation: "summary" } ],
      [ revisions_path, { text: "修正", base_revision: 0 } ]
    ]
  end

  def create_batch(membership, source, submission_id: SecureRandom.uuid)
    submission = AiAudioSubmission.create!(organization: @organization, organization_membership: membership, submission_id: submission_id,
      processing_mode: "batch", started_at: Time.current, request_max_audio_ms: 1, request_max_recordings: 1, preparation_timeout_ms: 1)
    job = AiAudioJob.create!(organization: @organization, organization_membership: membership, ai_audio_submission: submission, source: source,
      submission_id: submission.submission_id, state: "completed", source_sha256: "a" * 64, source_duration_ms: 90_000,
      processing_options: { "detection" => "silence", "transcription" => "cloud", "gemini" => false })
    [ submission, job ]
  end

  def create_audio(name)
    @organization.drive_items.create!(name: name, item_type: :file, owner_user: @owner, extension: "mp3",
      storage_key: "#{SecureRandom.uuid}.mp3", content_type: "audio/mpeg")
  end
end
