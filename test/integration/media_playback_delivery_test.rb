require "test_helper"
require "fileutils"

class MediaPlaybackDeliveryTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:one)
    @item = drive_items(:child_file)
    storage_key = "playback-delivery-#{SecureRandom.uuid}.mp3"
    @item.update_columns(
      name: "録音",
      extension: "mp3",
      storage_key: storage_key,
      blob_path: DriveItem.storage_relative_path_for(storage_key),
      content_type: "audio/mpeg",
      file_hash: Digest::SHA256.hexdigest(storage_key),
      file_size: 8,
      deleted_at: nil,
      purged_at: nil
    )
    @original_path = @item.absolute_storage_path
    FileUtils.mkdir_p(@original_path.dirname)
    File.binwrite(@original_path, "original")
    path = MediaPreviews::PlaybackCachePath.new(drive_item: @item).absolute_path
    FileUtils.mkdir_p(path.dirname)
    File.binwrite(path, "mp4")
  end

  teardown do
    FileUtils.rm_f(@original_path)
    MediaPreviews::CachePath.delete_item_cache(organization_id: @item.organization_id, drive_item_id: @item.id)
  end

  test "再生専用ファイルの配信をNginxへ委譲する" do
    sign_in @user

    get playback_path(@item), headers: { "Range" => "bytes=0-1" }

    assert_response :ok
    assert_match(
      %r{\A/internal/previews/organization-#{@item.organization_id}/drive-item-#{@item.id}/playback-v1/[0-9a-f]{16}\.mp4\z},
      response.headers["X-Accel-Redirect"]
    )
    assert_equal "audio/mp4", response.headers["Content-Type"]
    assert_equal "inline", response.headers["Content-Disposition"]
    assert response.body.empty?
  end

  test "streamとdownloadはこれまでどおり元ファイルを返す" do
    %w[stream download].each do |action|
      sign_in @user
      get "/api/v1/organizations/#{@user.organization_id}/drive_items/#{@item.id}/#{action}"

      assert_response :ok
      assert_equal "/internal/storage/drive_items/#{@item.storage_key}", response.headers["X-Accel-Redirect"]
      assert_equal "audio/mpeg", response.headers["Content-Type"]
    end
  end

  test "Range requestが続いても操作履歴は1件だけ残す" do
    assert_difference "DriveItemAccessLog.where(action: 'stream', drive_item: @item).count", 1 do
      3.times do |index|
        sign_in @user
        get playback_path(@item), headers: { "Range" => "bytes=#{index}-" }
        assert_response :ok
      end
    end
  end

  test "未認証では配信しない" do
    get playback_path(@item)

    assert_response :unauthorized
    assert_nil response.headers["X-Accel-Redirect"]
  end

  test "別organizationと削除済みのitemは配信しない" do
    sign_in @user
    get playback_path(drive_items(:two))
    assert_response :not_found

    @item.update_columns(deleted_at: Time.current)
    sign_in @user
    get playback_path(@item)
    assert_response :not_found
    assert_nil response.headers["X-Accel-Redirect"]
  end

  test "元ファイルを失ったitemはcacheが残っていても配信しない" do
    FileUtils.rm_f(@original_path)
    sign_in @user

    get playback_path(@item)

    assert_response :not_found
  end

  test "MP3以外は415を返し操作履歴を残さない" do
    @item.update_columns(content_type: "audio/wav")
    sign_in @user

    assert_no_difference "DriveItemAccessLog.count" do
      get playback_path(@item)
    end

    assert_response :unsupported_media_type
  end

  test "変換できないMP3は元ファイルへ切り替えられるようエラーを返す" do
    # cache を無効にし、MP3 として読めない Original を変換させる。FFmpeg の有無で状態コードだけが変わる。
    @item.update_columns(file_hash: Digest::SHA256.hexdigest("broken"))
    sign_in @user

    assert_no_difference "DriveItemAccessLog.count" do
      get playback_path(@item)
    end

    assert_includes [ 422, 503 ], response.status
    assert_nil response.headers["X-Accel-Redirect"]
  end

  test "外部共有は共有の認可を通り範囲外のitemを拒否する" do
    token = share_token

    get "/api/v1/public/shares/#{token}/items/#{@item.id}/playback"
    assert_response :ok
    assert_equal "audio/mp4", response.headers["Content-Type"]
    assert_includes response.headers["Cache-Control"], "no-store"
    log = DriveItemAccessLog.order(:id).last
    assert_equal [ "external_share", "preview" ], [ log.actor_kind, log.action ]

    get "/api/v1/public/shares/#{token}/items/#{drive_items(:two).id}/playback"
    assert_response :not_found
    assert_nil response.headers["X-Accel-Redirect"]
  end

  test "パスワード付きの外部共有は解除前に配信しない" do
    get "/api/v1/public/shares/#{share_token(password_protected: true)}/items/#{@item.id}/playback"

    assert_response :unauthorized
    assert_nil response.headers["X-Accel-Redirect"]
  end

  private

  def playback_path(item)
    "/api/v1/organizations/#{@user.organization_id}/drive_items/#{item.id}/playback"
  end

  def share_token(**options)
    result = ExternalShares::CreateService.new(
      user: @user,
      params: {
        name: "音声共有",
        drive_item_ids: [ @item.id ],
        folder_share_mode: "snapshot",
        allow_download: false,
        allow_bulk_download: false,
        **options
      }
    ).call
    assert result.success?, result.error_message
    result.raw_token
  end
end
