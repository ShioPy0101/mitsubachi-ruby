require "test_helper"

class OfflineTranscriptsTest < ActionDispatch::IntegrationTest
  setup do
    @actor = users(:one)
    @organization = organizations(:one)
    @membership = @actor.active_membership_for(@organization)
    configure_ai!(@organization, { "enabled" => true, "transcription" => "cloud" })
    @organization.update!(offline_transcripts_allowed: true)
    @path = "/api/v1/organizations/#{@organization.id}/offline_transcripts"
    @recording = create_audio!("録音")
    @job = AiAudioJob.create!(organization: @organization, organization_membership: @membership, source: @recording, state: "completed",
      submission_id: SecureRandom.uuid, processing_options: { "transcription" => "cloud" })
    @material = create_audio!("素材")
    @segment = @job.ai_audio_segments.create!(drive_item: @material, position: 1, start_ms: 1000, end_ms: 3000)
    @analysis = @segment.create_ai_audio_analysis!(transcription_state: "succeeded", transcription_method: "cloud", source_sha256: "b" * 64,
      transcription: "到着です。", summary_state: "succeeded", summary: { "summary" => "到着の案内", "filename_title" => "到着放送", "corrected_transcription" => "到着です。" })
    sign_in_with_magic_link(@actor)
  end

  test "録音と素材の、読むのに要る項目だけを返す" do
    get "#{@path}/#{@recording.id}"
    assert_response :ok
    assert_equal "private, no-store", response.headers["Cache-Control"]
    data = response.parsed_body.fetch("data")
    assert_equal %w[drive_item_id materials name sentences summary version], data.keys.sort
    assert_equal [ @recording.id, @recording.filename ], data.values_at("drive_item_id", "name")
    # 文章区間の無い結果では、素材ごとの本文を残す。
    assert_equal [ { "start_ms" => 1000, "end_ms" => 3000, "title" => "到着放送", "summary" => "到着の案内", "text" => "到着です。" } ], data["materials"]

    get "#{@path}/#{@material.id}"
    assert_equal [ "到着の案内", [ { "start_ms" => 0, "end_ms" => 2000, "title" => nil, "summary" => nil, "text" => "到着です。" } ] ],
      response.parsed_body.fetch("data").values_at("summary", "materials")
  end

  test "見られなくなったファイルを除き、名前と本文の変更で版が変わる" do
    other = organizations(:two).drive_items.create!(name: "別の組織", owner_user: users(:two), item_type: :file,
      extension: "mp3", storage_key: "#{SecureRandom.uuid}.mp3", content_type: "audio/mpeg")
    ids = [ @recording.id, @material.id, create_audio!("文字起こしなし").id, other.id, 0 ]
    before = versions(ids)
    assert_equal [ @recording.id, @material.id ].sort, before.keys.sort
    assert_equal before, versions(ids)
    get "#{@path}/#{@recording.id}"
    assert_equal before[@recording.id], response.parsed_body.dig("data", "version")

    travel 1.second
    @recording.update!(name: "改名")
    renamed = versions(ids)
    assert_not_equal before[@recording.id], renamed[@recording.id]
    assert_equal before[@material.id], renamed[@material.id]

    @analysis.update!(transcription: "発車です。")
    assert_not_equal renamed[@recording.id], versions(ids)[@recording.id]

    @recording.update!(deleted_at: Time.current)
    assert_equal [ @material.id ], versions(ids).keys
    get "#{@path}/#{@recording.id}"
    assert_response :not_found
  end

  test "組織の禁止、AIの停止、所属の終了で取得できず、設定の画面にも許可していないと伝える" do
    assert offline_preference
    @organization.update!(offline_transcripts_allowed: false)
    assert_forbidden
    assert_not offline_preference

    @organization.update!(offline_transcripts_allowed: true)
    @organization.ai_usage_policy.update!(ai_enabled: false)
    assert_forbidden

    @organization.ai_usage_policy.update!(ai_enabled: true)
    @membership.update!(status: :suspended)
    get @path, params: { ids: [ @recording.id ] }
    assert_response :not_found
    # システム管理者は閲覧できるが、所属していない組織のものは端末に残せない。
    @actor.update!(role: :system_admin)
    assert_forbidden
  end

  test "一度に確かめる件数を制限する" do
    get @path, params: { ids: (1..201).to_a }
    assert_response :bad_request
  end

  test "オフライン保存の許可は、システム管理者だけが変更でき、操作ログに残す" do
    policy = "/api/v1/system_admin/organizations/#{@organization.id}/offline_policy"
    patch policy, params: { offline_transcripts_allowed: false }, as: :json
    assert_response :forbidden

    admin = users(:two)
    admin.update!(role: :system_admin)
    sign_in_with_magic_link(admin)
    get policy
    assert_equal true, response.parsed_body.dig("data", "offline_transcripts_allowed")
    patch policy, params: { offline_transcripts_allowed: "no" }, as: :json
    assert_response :unprocessable_content
    patch policy, params: { offline_transcripts_allowed: false }, as: :json
    assert_response :ok
    assert_not @organization.reload.offline_transcripts_allowed
    assert @organization.operation_logs.exists?(operation_type: "organization.offline_policy_updated")
  end

  private

  def versions(ids)
    get @path, params: { ids: ids }
    assert_response :ok
    response.parsed_body.fetch("data").to_h { |entry| entry.values_at("drive_item_id", "version") }
  end

  def assert_forbidden
    get @path, params: { ids: [ @recording.id ] }
    assert_response :forbidden
    get "#{@path}/#{@recording.id}"
    assert_response :forbidden
  end

  def offline_preference
    get "/api/v1/organizations/#{@organization.id}/audio_preferences"
    response.parsed_body.dig("data", "offline_transcripts")
  end

  def create_audio!(name)
    @organization.drive_items.create!(name: name, owner_user: @actor, item_type: :file, extension: "mp3",
      storage_key: "#{SecureRandom.uuid}.mp3", content_type: "audio/mpeg", file_hash: "b" * 64)
  end
end
