require "test_helper"

class AiMaterialSettingsApiTest < ActionDispatch::IntegrationTest
  setup do
    @organization = organizations(:one)
    @member = users(:one)
    @membership = @member.active_membership_for(@organization)
    @base_path = "/api/v1/organizations/#{@organization.id}"
    @system_path = "/api/v1/system_admin/organizations/#{@organization.id}/feature_flags"
  end

  test "組織管理者は提供範囲を変更できず、別組織の設定も取得できない" do
    @membership.update!(role: :organization_admin)
    sign_in_with_magic_link(@member)
    patch "#{@system_path}/audio_search", params: { enabled: true }, as: :json
    assert_response :not_found
    get "/api/v1/organizations/#{organizations(:two).id}/feature_flags"
    assert_response :not_found
  end

  test "音声整理の処理方式と組織上限の変更はシステム管理者に限定される" do
    path = "/api/v1/system_admin/organizations/#{@organization.id}/ai_audio_settings"
    @membership.update!(role: :organization_admin)
    sign_in_with_magic_link(@member)
    patch path, params: { processing_options: { enabled: true } }, as: :json
    assert_response :forbidden
    admin = users(:two)
    admin.update!(role: :system_admin)
    sign_in_with_magic_link(admin)
    patch path, params: { processing_options: { enabled: true, detection: "silence", transcription: "cloud", gemini: true }, limits: { summary_daily_requests: 5 } }, as: :json
    assert_response :ok
    assert_equal "cloud", response.parsed_body.dig("data", "processing_options", "transcription")
    assert_equal 5, response.parsed_body.dig("data", "limits", "summary_daily_requests")

    patch path, params: { limits: { summary_daily_requests: 120, cloud_audio_daily_ms: 7_200_000 } }, as: :json
    assert_response :ok
    assert_equal 120, response.parsed_body.dig("data", "limits", "summary_daily_requests")
    assert_equal 7_200_000, response.parsed_body.dig("data", "limits", "cloud_audio_daily_ms")

    patch path, params: { processing_options: { bitrate_kbps: 128 } }, as: :json
    assert_response :ok
    assert_equal "cloud", response.parsed_body.dig("data", "processing_options", "transcription")
    assert_equal 128, response.parsed_body.dig("data", "processing_options", "bitrate_kbps")

    [ -1, 1.5, 2**31 ].each do |invalid|
      patch path, params: { limits: { summary_daily_requests: invalid } }, as: :json
      assert_response :unprocessable_content
    end
  end

  test "利用許可と所属権限が揃った組織だけで Drive の素材整理を提供する" do
    admin = users(:two)
    admin.update!(role: :system_admin)
    system_path = "/api/v1/system_admin/organizations/#{@organization.id}"
    prefs_path = "#{@base_path}/audio_preferences"
    member_path = "#{system_path}/members/#{@member.id}/ai_material_settings"

    sign_in_with_magic_link(admin)
    patch "#{system_path}/ai_audio_settings", params: {
      materials_allowed: true, processing_options: { transcription: "cloud", gemini: true }
    }, as: :json
    assert_response :ok
    assert response.parsed_body.dig("data", "materials_allowed")

    get prefs_path
    assert_response :ok
    assert_nil response.parsed_body.dig("data", "audio_organizing")
    assert_equal false, response.parsed_body.dig("data", "ai_materials", "upload")

    patch member_path, params: { enabled: true, can_upload: true, can_split: true, can_analyze: true }, as: :json
    assert_response :ok

    %i[member organization_admin].each do |role|
      @membership.update!(role: role)
      sign_in_with_magic_link(@member)
      get prefs_path
      assert_response :ok
      assert response.parsed_body.dig("data", "ai_materials", "upload")
      assert_equal "cloud", response.parsed_body.dig("data", "audio_organizing", "transcription")
      get "/api/v1/organizations/#{organizations(:two).id}/audio_preferences"
      assert_response :not_found
    end

    sign_in_with_magic_link(admin)
    patch "#{system_path}/ai_audio_settings", params: { materials_allowed: false }, as: :json
    assert_response :ok
    assert_equal "cloud", response.parsed_body.dig("data", "processing_options", "transcription")
    get member_path
    assert_response :ok
    assert response.parsed_body.dig("data", "permissions", "can_upload")

    sign_in_with_magic_link(@member)
    get prefs_path
    assert_response :ok
    assert_nil response.parsed_body.dig("data", "audio_organizing")
    assert_equal false, response.parsed_body.dig("data", "ai_materials", "upload")
    post "#{@base_path}/ai_audio_uploads"
    assert_response :forbidden

    sign_in_with_magic_link(admin)
    patch "#{system_path}/ai_audio_settings", params: { materials_allowed: true }, as: :json
    assert_response :ok
    sign_in_with_magic_link(@member)
    get prefs_path
    assert_response :ok
    assert_equal "cloud", response.parsed_body.dig("data", "audio_organizing", "transcription")
  end

  test "アップロードポリシーは組織のAI許可と別に変更する" do
    admin = users(:two)
    admin.update!(role: :system_admin)
    path = "/api/v1/system_admin/organizations/#{@organization.id}/upload_policy"
    sign_in_with_magic_link(admin)
    patch path, params: { audio_only_uploads: true }, as: :json
    assert_response :ok
    assert response.parsed_body.dig("data", "audio_only_uploads")
    assert_nil @organization.reload.ai_material_tenant_setting
    assert @organization.operation_logs.exists?(operation_type: "organization.upload_policy_updated")
    sign_in_with_magic_link(@member)
    get "#{@base_path}/upload_policy"
    assert_response :ok
    assert response.parsed_body.dig("data", "audio_only_uploads")
    patch path, params: { audio_only_uploads: false }, as: :json
    assert_response :forbidden
  end

  test "通常の音声限定アップロードはAI有効化とは独立し、拡張子の偽装を拒否する" do
    sign_in_with_magic_link(@member)
    @organization.update!(audio_only_uploads: true)
    Tempfile.create([ "fake", ".mp3" ]) do |file|
      file.write("this is not audio")
      file.flush
      upload = Rack::Test::UploadedFile.new(file.path, "audio/mpeg")
      assert_no_difference "DriveItem.count" do
        post "#{@base_path}/drive_items", params: { file: upload, name: "fake", item_type: "file" }
        assert_response :unsupported_media_type
      end
    end
    get "#{@base_path}/audio_preferences"
    assert_response :ok
    assert_equal true, response.parsed_body.dig("data", "audio_only_uploads")
    assert_equal false, response.parsed_body.dig("data", "enabled")
  end

  test "AIアップロードを権限と実ファイルの種類で検査する" do
    sign_in_with_magic_link(@member)
    post "#{@base_path}/ai_audio_uploads"
    assert_response :forbidden

    @membership.create_ai_material_membership_setting!(enabled: true, can_upload: true)
    @organization.create_ai_material_tenant_setting!(processing_options: { "enabled" => true })
    Tempfile.create([ "fake-audio", ".mp3" ]) do |file|
      file.write("this file is not audio")
      file.flush
      upload = Rack::Test::UploadedFile.new(file.path, "audio/mpeg")
      assert_no_difference "DriveItem.count" do
        post "#{@base_path}/ai_audio_uploads", params: { file: upload, name: "fake-audio" }
        assert_response :unsupported_media_type
      end
    end

    Tempfile.create([ "source", ".wav" ]) do |file|
      file.binmode
      samples = "\0" * 160
      wave = "RIFF" + [ 36 + samples.bytesize ].pack("V") + "WAVEfmt " +
        [ 16, 1, 1, 8000, 16000, 2, 16 ].pack("VvvVVvv") +
        "data" + [ samples.bytesize ].pack("V") + samples
      file.write(wave)
      file.flush
      upload = Rack::Test::UploadedFile.new(file.path, "audio/wav")
      assert_difference "DriveItem.count" do
        post "#{@base_path}/ai_audio_uploads", params: { file: upload, name: "source" }
        assert_response :created
      end
      item = @organization.drive_items.find(response.parsed_body.fetch("id"))
      assert_equal Digest::SHA256.hexdigest(wave), item.file_hash
    end
  end

  test "廃止した汎用機能フラグAPIは公開Railsと内部AI APIの双方から除去されている" do
    sign_in_with_magic_link(@member)
    path = "/internal/ai/v1/organizations/#{@organization.id}/feature_flags"
    get path
    assert_response :not_found

    rack_app, = Rack::Builder.parse_file(Rails.root.join("config/ai_internal.ru").to_s)
    response = Rack::MockRequest.new(rack_app).get(path)
    assert_equal 404, response.status
  end

  test "システム管理者は提供済みの利用権限だけを対象組織の所属に付与できる" do
    @membership.update!(role: :organization_admin)
    sign_in_with_magic_link(@member)
    path = "/api/v1/system_admin/organizations/#{@organization.id}/members/#{@member.id}/ai_material_settings"
    patch path, params: { enabled: true }, as: :json
    assert_response :forbidden

    admin = users(:two)
    admin.update!(role: :system_admin)
    sign_in_with_magic_link(admin)
    @organization.create_ai_material_tenant_setting!(processing_options: { "enabled" => true })
    patch path, params: { enabled: true, can_analyze: true }, as: :json
    assert_response :forbidden
    assert_nil @membership.reload.ai_material_membership_setting

    patch path, params: { enabled: true, can_upload: true }, as: :json
    assert_response :ok
    assert_equal true, response.parsed_body.dig("data", "permissions", "can_upload")
    assert_equal false, response.parsed_body.dig("data", "available", "can_analyze")
    assert_not response.parsed_body.fetch("data").key?("limits")

    patch path, params: { limits: { summary_daily_requests: 0 }, can_upload: false }, as: :json
    assert_response :bad_request
    assert @membership.reload.ai_material_membership_setting.can_upload?
  end
end
