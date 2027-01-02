require "test_helper"

# 音声区間のダウンロードを、だれに許し、いつファイルアクセス履歴に残すか。
class AudioExportAccessTest < ActionDispatch::IntegrationTest
  setup do
    @owner = users(:one)
    @admin = users(:two)
    @organization = organizations(:one)
    @membership = @owner.active_membership_for(@organization)
    configure_ai!(@organization, { "enabled" => true })
    content = "RIFF" + [ 196 ].pack("V") + "WAVEfmt " + [ 16, 1, 1, 8000, 16000, 2, 16 ].pack("VvvVVvv") + "data" + [ 160 ].pack("V") + "\0" * 160
    sha256 = Digest::SHA256.hexdigest(content)
    @source = @organization.drive_items.create!(name: "元音声", owner_user: @owner, item_type: :file, extension: "wav", content_type: "audio/wav",
      storage_key: "#{SecureRandom.uuid}.wav", file_hash: sha256, file_size: content.bytesize)
    @file = @source.absolute_storage_path
    FileUtils.mkdir_p(@file.dirname)
    @file.binwrite(content)
    @job = AiAudioJob.create!(organization: @organization, organization_membership: @membership, source: @source, submission_id: SecureRandom.uuid,
      state: "completed", source_sha256: sha256, source_duration_ms: 90_000)
    @segment = @job.ai_audio_segments.create!(drive_item: @source, position: 1, start_ms: 60_000, end_ms: 90_000)
    @segment.create_ai_audio_analysis!(source_sha256: sha256, transcription_state: "succeeded", transcription: "次は渋谷です。")
    @base = "/api/v1/organizations/#{@organization.id}/drive_items/#{@source.id}"
  end

  teardown { FileUtils.rm_f(@file) }

  test "所属の無いシステム管理者のダウンロードを、生成側が引き取った時点で本人の接続元とともに1件残す" do
    sign_in_system_admin
    token = nil
    # 発行と許可だけでは配信されていないので、まだ残さない。
    assert_no_difference "DriveItemAccessLog.count" do
      token = issue!
      allow!(token, headers: { "User-Agent" => "AdminBrowser/1.0", "X-Request-Id" => "admin-download" })
    end
    assert_difference "DriveItemAccessLog.count", 1 do
      status, data = claim(token)
      assert_equal 200, status
      assert_equal [ [ 60_000, 90_000 ] ], data.dig("data", "ranges")
      # 引き取りは1回だけ。生成側が繰り返しても、配信も履歴も増えない。
      assert_equal 404, claim(token).first
    end

    log = access_logs.sole
    assert_equal [ @admin.id, @organization.id, true, "user" ], [ log.user_id, log.organization_id, log.actor_system_admin, log.actor_kind ]
    assert_equal [ "127.0.0.1", "AdminBrowser/1.0", "admin-download" ], [ log.ip_address, log.user_agent, log.request_id ]
    assert_equal({ "filename" => "元音声.wav", "audio_job_id" => @job.id, "selected_count" => 1, "range_count" => 1, "duration_ms" => 30_000 },
      log.metadata.slice("filename", "audio_job_id", "selected_count", "range_count", "duration_ms"))
    assert_empty AiAudioExportRequest.all
    assert_empty @admin.organization_memberships.where(organization: @organization)
  end

  test "元音声全体を素材に依存せず加工して書き出し、アクセス履歴も残す" do
    sign_in_with_magic_link(@owner)
    params = { span_ids: [], selection: "source", before_ms: 0, after_ms: 0,
      gain_db: 6.5, channel_output: "stereo", channel_use: "left" }
    post "#{@base}/audio_transcripts/#{@job.id}/exports", params: params, as: :json
    assert_response :created
    data = response.parsed_body.fetch("data")
    assert_equal 90_000, data.fetch("duration_ms")
    allow!(data.fetch("token"))
    status, manifest = claim(data.fetch("token"))
    assert_equal 200, status
    assert_equal [ [ [ 0, 90_000 ] ], 1, 6.5, "stereo", "left" ],
      manifest.fetch("data").values_at("ranges", "selected_count", "gain_db", "channel_output", "channel_use")
    assert_equal 90_000, access_logs.sole.metadata.fetch("duration_ms")

    [ { span_ids: [ @segment.id ] }, { before_ms: 1000 }, { after_ms: 1000 } ].each do |invalid|
      post "#{@base}/audio_transcripts/#{@job.id}/exports", params: params.merge(invalid), as: :json
      assert_response :unprocessable_entity
    end
    @job.update!(source_sha256: "0" * 64)
    post "#{@base}/audio_transcripts/#{@job.id}/exports", params: params, as: :json
    assert_response :unprocessable_entity
  end

  test "未所属システム管理者のダウンロード履歴はシステム管理画面だけに見せる" do
    sign_in_system_admin
    download!
    admin_log = access_logs.sole
    reset!
    sign_in_with_magic_link(@owner)
    download!
    member_log = access_logs.where(user: @owner).sole
    assert_equal false, member_log.actor_system_admin

    path = "/api/v1/organization_management/organizations/#{@organization.id}/drive_item_access_logs"
    @membership.update!(role: :organization_admin)
    get path
    ids = response.parsed_body.fetch("data").pluck("id")
    assert_includes ids, member_log.id
    assert_not_includes ids, admin_log.id

    reset!
    sign_in_with_magic_link(@admin)
    get path
    assert_response :ok
    ids = response.parsed_body.fetch("data").pluck("id")
    assert_includes ids, member_log.id
    assert_not_includes ids, admin_log.id

    @admin.organization_memberships.create!(organization: @organization, role: :member, status: :active)
    get path
    assert_response :ok
    assert_empty [ admin_log.id, member_log.id ] - response.parsed_body.fetch("data").pluck("id")

    get "/api/v1/admin/drive_item_access_logs", params: { action: "download_audio_segments" }
    assert_equal [ admin_log.id, member_log.id ].sort, response.parsed_body.fetch("data").pluck("id").sort
  end

  test "ダウンロードできるシステム管理者にも、本文の編集は所属が無ければ許さない" do
    sentence = @job.ai_audio_transcript_sentences.create!(position: 1, start_ms: 60_000, end_ms: 62_000, text: "次は渋谷です。", word_count: 1,
      precise: true, start_basis: "first")
    sign_in_system_admin
    download!
    post "#{@base}/audio_transcripts/#{@job.id}/sentences/#{sentence.id}/revisions", params: { text: "修正", base_revision: 0 }, as: :json
    assert_response :forbidden
    assert_equal 0, AiAudioTranscriptRevision.count
  end

  test "AI の利用を止めた組織では、システム管理者だけがダウンロードできる" do
    sign_in_with_magic_link(@owner)
    token = issue!
    allow!(token)
    @organization.ai_usage_policy.update!(ai_enabled: false)
    # 許可の後に止めた場合も、引き取りで拒む。
    assert_refused token
    post "#{@base}/audio_transcripts/#{@job.id}/exports", params: selection, as: :json
    assert_response :forbidden

    reset!
    sign_in_system_admin
    download!
    assert_equal [ @admin.id ], access_logs.pluck(:user_id)
  end

  test "許可の後に権限を失った利用者には配信せず、履歴も残さない" do
    sign_in_system_admin
    token = issue!
    allow!(token)
    @admin.update!(role: :member)
    assert_refused token
    @admin.update!(role: :system_admin, suspended_at: Time.current)
    assert_refused token

    reset!
    sign_in_with_magic_link(@owner)
    token = issue!
    allow!(token)
    @membership.update!(status: :suspended)
    assert_refused token
    assert_empty access_logs
  end

  test "許可していない・期限の切れた・接続元の無い・ほかの人のダウンロードは配信しない" do
    sign_in_system_admin
    token = issue!
    assert_refused token
    allow!(token)
    AiAudioExportRequest.sole.update!(expires_at: 1.second.ago)
    assert_refused token

    token = issue!
    allow!(token)
    AiAudioExportRequest.find_by!(token_digest: Digest::SHA256.hexdigest(token)).update!(authorized_ip_address: nil)
    assert_refused token

    token = issue!
    reset!
    sign_in_with_magic_link(@owner)
    get "#{@base}/audio_exports/#{token}/download"
    assert_response :not_found
    assert_empty access_logs
  end

  test "履歴を保存できなければ配信せず、引き取りも取り消す" do
    sign_in_system_admin
    token = issue!
    allow!(token)
    failure = DriveItemAccessLogs::Recorder::Result.failure("保存できません")
    recorder = DriveItemAccessLogs::Recorder
    original = recorder.instance_method(:call)
    recorder.define_method(:call) { failure }
    begin
      status, data = claim(token)
      assert_equal [ 503, { "error" => "audit_unavailable" } ], [ status, data ]
    ensure
      recorder.define_method(:call, original)
    end
    assert_empty access_logs
    assert_equal 200, claim(token).first
    assert_equal 1, access_logs.count
  end

  test "所属の無い一般の利用者はダウンロードできない" do
    sign_in_with_magic_link(@admin)
    post "#{@base}/audio_transcripts/#{@job.id}/exports", params: selection, as: :json
    assert_response :not_found
    assert_equal 0, AiAudioExportRequest.count
  end

  private

  def sign_in_system_admin
    @admin.update!(role: :system_admin)
    sign_in_with_magic_link(@admin)
  end

  def selection
    { span_ids: [ @segment.id ], selection: "materials", before_ms: 0, after_ms: 0 }
  end

  def issue!
    post "#{@base}/audio_transcripts/#{@job.id}/exports", params: selection, as: :json
    assert_response :created
    response.parsed_body.dig("data", "token")
  end

  def allow!(token, headers: {})
    get "#{@base}/audio_exports/#{token}/download", headers: headers
    assert_response :ok
    assert_equal "/internal/audio-exports/#{token}", response.headers["X-Accel-Redirect"]
  end

  def download!
    token = issue!
    allow!(token)
    assert_equal 200, claim(token).first
  end

  # 生成側（Go）が使う内部 API。
  def claim(token)
    status, _, body = AiMaterials::InternalApi.new.call(Rack::MockRequest.env_for("/internal/ai/v1/audio_exports/#{token}/claim", method: "POST"))
    [ status, JSON.parse(body.join) ]
  end

  def assert_refused(token)
    assert_no_difference "DriveItemAccessLog.count" do
      assert_equal [ 404, { "error" => "export_unavailable" } ], claim(token)
    end
  end

  def access_logs
    DriveItemAccessLog.where(action: "download_audio_segments")
  end
end
