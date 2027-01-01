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

  test "組織のAI設定は適用中のポリシーを返し、組織単位の変更を拒否する" do
    path = "/api/v1/system_admin/organizations/#{@organization.id}/ai_audio_settings"
    @membership.update!(role: :organization_admin)
    sign_in_with_magic_link(@member)
    patch path, params: { processing_options: { bitrate_kbps: 128 } }, as: :json
    assert_response :forbidden
    admin = users(:two)
    admin.update!(role: :system_admin)
    sign_in_with_magic_link(admin)
    @organization.update!(ai_usage_policy: ai_usage_policies(:whisper))

    get path
    assert_response :ok
    data = response.parsed_body.fetch("data")
    assert_equal "Whisper", data.dig("ai_usage_policy", "name")
    assert data.fetch("materials_allowed")
    assert_equal "cloud", data.dig("processing_options", "transcription")
    assert_equal "whisper", data.fetch("cloud_transcription_provider")

    [ { materials_allowed: true }, { limits: { summary_daily_requests: 5 } }, { cloud_transcription_provider: "whisper" },
      { analysis_paused: true }, { processing_options: { transcription: "browser" } } ].each do |body|
      patch path, params: body, as: :json
      assert_response :unprocessable_content
      assert_equal "managed_by_policy", response.parsed_body.dig("error", "code")
    end

    patch path, params: { processing_options: { bitrate_kbps: 128 } }, as: :json
    assert_response :unprocessable_content
    assert_equal "managed_by_policy", response.parsed_body.dig("error", "code")
    assert_equal 96, @organization.reload.ai_usage_policy.audio_split_settings.fetch("bitrate_kbps")
  end

  test "新規組織は標準ポリシーで素材整理を利用でき、ポリシーの変更がすぐ反映される" do
    admin = users(:two)
    admin.update!(role: :system_admin)
    organization = Organization.create!(name: "New audio tenant")
    assert_equal ai_usage_policies(:browser), organization.ai_usage_policy
    base_path = "/api/v1/organizations/#{organization.id}"

    # 有効な所属の作成は招待受諾後と同じ状態で、AI用のレコードは作らない。
    membership = organization.organization_memberships.create!(user: @member, role: :member, status: :active)
    %i[member organization_admin].each do |role|
      membership.update!(role: role)
      sign_in_with_magic_link(@member)
      get "#{base_path}/audio_preferences"
      assert_response :ok
      assert response.parsed_body.dig("data", "enabled")
      assert_equal "browser", response.parsed_body.dig("data", "audio_organizing", "transcription")
      get "/api/v1/organizations/#{organizations(:two).id}/audio_preferences"
      assert_response :not_found
    end

    sign_in_with_magic_link(admin)
    patch "/api/v1/system_admin/ai_usage_policies/assignments",
      params: { organization_ids: [ organization.id ], ai_usage_policy_id: ai_usage_policies(:disabled).id }, as: :json
    assert_response :ok

    sign_in_with_magic_link(@member)
    get "#{base_path}/audio_preferences"
    assert_response :ok
    assert_nil response.parsed_body.dig("data", "audio_organizing")
    assert_equal false, response.parsed_body.dig("data", "enabled")
    post "#{base_path}/ai_audio_uploads"
    assert_response :forbidden
    post "#{base_path}/ai_audio_jobs"
    assert_response :forbidden

    ai_usage_policies(:disabled).update!(ai_enabled: true, transcription_method: "gemini", cloud_correction: true)
    get "#{base_path}/audio_preferences"
    assert_response :ok
    assert_equal "cloud", response.parsed_body.dig("data", "audio_organizing", "transcription")
    assert_equal false, response.parsed_body.dig("data", "audio_organizing", "content_placement")

    # 保存先を選ぶのは固有名詞補正と同じモデルなので、その許可に従う。
    ai_usage_policies(:disabled).update!(proper_noun_correction: true)
    get "#{base_path}/audio_preferences"
    assert_equal true, response.parsed_body.dig("data", "audio_organizing", "content_placement")
  end

  test "アップロードポリシーは組織のAI許可と別に変更する" do
    admin = users(:two)
    admin.update!(role: :system_admin)
    path = "/api/v1/system_admin/organizations/#{@organization.id}/upload_policy"
    sign_in_with_magic_link(admin)
    patch path, params: { audio_only_uploads: true }, as: :json
    assert_response :ok
    assert response.parsed_body.dig("data", "audio_only_uploads")
    assert @organization.operation_logs.exists?(operation_type: "organization.upload_policy_updated")
    sign_in_with_magic_link(@member)
    get "#{@base_path}/upload_policy"
    assert_response :ok
    assert response.parsed_body.dig("data", "audio_only_uploads")
    patch path, params: { audio_only_uploads: false }, as: :json
    assert_response :forbidden
  end

  test "命名の参考例は組織の管理者だけが変更でき、自組織にだけ保存して操作ログに残す" do
    configure_ai!(@organization, { "enabled" => true })
    path = "#{@base_path}/audio_preferences"
    body = { naming_examples: [ "駅名_放送種別", "", " 東京駅_発車放送 " ] }
    patch path, params: body, as: :json
    assert_response :unauthorized

    sign_in_with_magic_link(@member)
    @membership.update!(role: :member)
    patch path, params: body, as: :json
    assert_response :forbidden
    get path
    assert_equal [ [], false ], response.parsed_body.fetch("data").values_at("naming_examples", "can_manage")

    @membership.update!(role: :organization_admin)
    patch path, params: body, as: :json
    assert_response :ok
    assert_equal [ [ "駅名_放送種別", "東京駅_発車放送" ], true ], response.parsed_body.fetch("data").values_at("naming_examples", "can_manage")
    assert_equal [ "駅名_放送種別", "東京駅_発車放送" ], @organization.reload.naming_examples
    log = @organization.operation_logs.where(operation_type: "organization.naming_examples_updated").sole
    assert_equal [ [], [ "駅名_放送種別", "東京駅_発車放送" ] ], log.change_set.fetch("naming_examples")

    # 他組織は、存在も分からないようにする。
    patch "/api/v1/organizations/#{organizations(:two).id}/audio_preferences", params: body, as: :json
    assert_response :not_found
    assert_empty organizations(:two).reload.naming_examples

    [ "駅名", [ "あ" * 51 ], [ 1 ], 21.times.map(&:to_s) ].each do |bad|
      patch path, params: { naming_examples: bad }, as: :json
      assert_response :unprocessable_content, bad.inspect
    end
    assert_equal 2, @organization.reload.naming_examples.size

    patch path, params: { naming_examples: [] }, as: :json
    assert_response :ok
    assert_empty @organization.reload.naming_examples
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

  test "MP3強制変換中はWAVの直接アップロードと拡張子の偽装を拒否する" do
    sign_in_with_magic_link(@member)
    @organization.ai_usage_policy.update!(force_mp3_uploads: true)
    get "#{@base_path}/upload_policy"
    assert_response :ok
    assert response.parsed_body.dig("data", "force_mp3_uploads")
    samples = "\0" * 160
    wave = "RIFF" + [ 36 + samples.bytesize ].pack("V") + "WAVEfmt " +
      [ 16, 1, 1, 8000, 16000, 2, 16 ].pack("VvvVVvv") + "data" + [ samples.bytesize ].pack("V") + samples
    %w[wav mp3 txt].each do |extension|
      Tempfile.create([ "source", ".#{extension}" ]) do |file|
        file.binmode
        file.write(wave)
        file.flush
        upload = Rack::Test::UploadedFile.new(file.path, "application/octet-stream")
        assert_no_difference "DriveItem.count" do
          post "#{@base_path}/drive_items", params: { file: upload, name: "source", item_type: "file" }
          assert_response :unsupported_media_type
          assert_equal "mp3_upload_required", response.parsed_body.dig("error", "code")
        end
      end
    end
  end

  test "MP3強制変換中もMP3と変換の対象外のファイルは保存し、ID3付きのWAVとRF64は拒む" do
    sign_in_with_magic_link(@member)
    @organization.ai_usage_policy.update!(force_mp3_uploads: true)
    id3 = "ID3\x03\0\0\0\0\x01\x00".b + "\0".b * 128
    wave = "\x24\0\0\0WAVEfmt ".b + "\0".b * 64
    mp3 = "\xFF\xFB\x90\x64".b + "\0".b * 413
    upload = lambda do |name, extension, body|
      Tempfile.create([ name, ".#{extension}" ], binmode: true) do |file|
        file.write(body)
        file.flush
        post "#{@base_path}/drive_items", params: { name: name, item_type: "file",
          file: Rack::Test::UploadedFile.new(file.path, "application/octet-stream") }
      end
    end

    { "id3-wav" => id3 + "RIFF".b + wave, "rf64" => "RF64".b + wave }.each do |name, body|
      assert_no_difference -> { DriveItem.count }, name do
        upload.call(name, "mp3", body)
      end
      assert_response :unsupported_media_type, name
      assert_equal "mp3_upload_required", response.parsed_body.dig("error", "code"), name
    end

    [ [ "plain", "mp3", mp3 ], [ "tagged", "mp3", id3 + mp3 ], [ "padded", "mp3", "\0".b * 8 + mp3 ],
      [ "layer2", "mp2", "\xFF\xFD\x90\x64".b + "\0".b * 413 ], [ "lossless", "flac", "fLaC".b + "\0".b * 64 ], [ "notes", "txt", "memo" ] ].each do |name, extension, body|
      upload.call(name, extension, body)
      assert_response :created, name
      FileUtils.rm_f(DriveItem.find(response.parsed_body.fetch("id")).absolute_storage_path)
    end
  end

  test "MP3を強制する組織への移動は、単体・一括・フォルダの中身とゴミ箱のどれでもWAVを拒む" do
    destination = organizations(:two)
    destination.update!(ai_usage_policy: AiUsagePolicy.create!(name: "mp3-only", ai_enabled: false, transcription_method: "none",
      cloud_correction: false, force_mp3_uploads: true))
    @member.organization_memberships.find_or_create_by!(organization: destination) { |membership| membership.assign_attributes(role: :member, status: :active) }
    sign_in_with_magic_link(@member)
    folder = @organization.drive_items.create!(name: "mp3-move", owner_user: @member, item_type: :directory)
    wave = "RIFF\x24\0\0\0WAVEfmt ".b + "\0".b * 64
    paths = []
    create_file = lambda do |name, extension, content_type, body|
      item = @organization.drive_items.create!(name: name, owner_user: @member, item_type: :file, parent: folder, extension: extension,
        storage_key: "#{SecureRandom.uuid}.#{extension}", content_type: content_type, file_size: 1)
      if body
        paths << item.absolute_storage_path
        FileUtils.mkdir_p(paths.last.dirname)
        paths.last.binwrite(body)
      end
      item
    end
    move = ->(item) { patch "#{@base_path}/drive_items/#{item.id}/move", params: { destination_organization_id: destination.id }, as: :json }
    bulk_move = ->(items) { post "#{@base_path}/drive_items/bulk_move", params: { ids: items.map(&:id), destination_organization_id: destination.id }, as: :json }
    assert_blocked = lambda do |items|
      assert_response :unprocessable_content
      assert_equal "mp3_upload_required", response.parsed_body.dig("error", "code")
      items.each { |item| assert_equal @organization, item.reload.organization }
    end

    wav = create_file.call("wav", "wav", "audio/x-wav", wave)
    disguised = create_file.call("disguised", "txt", "text/plain", wave)
    # 保存時の記録では MP3 になっていても、アップロードと同じ判定で実データを確かめる。
    tagged = create_file.call("tagged", "mp3", "audio/mpeg", "ID3\x03\0\0\0\0\x01\x00".b + "\0".b * 128 + wave)
    mp3 = create_file.call("mp3", "mp3", "audio/mpeg", "\xFF\xFB\x90\x64".b + "\0".b * 413)
    flac = create_file.call("flac", "flac", "audio/flac", "fLaC".b + "\0".b * 64)
    text = create_file.call("text", "txt", "text/plain", "memo")
    [ wav, disguised, tagged ].each do |item|
      move.call(item)
      assert_blocked.call([ item ])
    end
    # 一件でも拒まれたら、先に処理したファイルも移さない。
    bulk_move.call([ mp3, wav ])
    assert_blocked.call([ mp3, wav ])

    parent = @organization.drive_items.create!(name: "mp3-move-parent", owner_user: @member, item_type: :directory)
    folder.update!(parent: parent)
    [ wav, disguised, tagged ].each { |item| item.update!(deleted_at: Time.current) }
    move.call(folder)
    assert_blocked.call([ folder, wav, mp3 ])

    missing = create_file.call("missing", "mp3", "audio/mpeg", nil)
    move.call(missing)
    assert_response :unprocessable_content
    assert_equal "storage_file_unreadable", response.parsed_body.dig("error", "code")
    assert_equal @organization, missing.reload.organization

    [ mp3, flac, text ].each do |item|
      move.call(item)
      assert_response :ok
      assert_equal destination, item.reload.organization
    end
  ensure
    paths&.each { |path| FileUtils.rm_f(path) }
  end

  test "AIアップロードを権限と実ファイルの種類で検査する" do
    sign_in_with_magic_link(@member)
    post "#{@base_path}/ai_audio_uploads"
    assert_response :forbidden

    configure_ai!(@organization, { "enabled" => true })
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

  test "廃止した所属別AI設定APIはシステム管理者からも利用できない" do
    admin = users(:two)
    admin.update!(role: :system_admin)
    sign_in_with_magic_link(admin)
    path = "/api/v1/system_admin/organizations/#{@organization.id}/members/#{@member.id}/ai_material_settings"
    get path
    assert_response :not_found
    patch path, params: { enabled: true }, as: :json
    assert_response :not_found
  end
end
