module MediaPreviews
  # 認可済み DriveItem の再生専用ファイルを用意し、Nginx 配信用 headers へ変換する。
  #
  # Range request の解釈は、stream と同じく X-Accel-Redirect 先の Nginx に任せる。
  class PlaybackDeliveryService
    Result = Data.define(:success?, :status, :error_message, :headers)

    # @param action [Symbol] 監査ログの操作名。login 利用者は Range request の重複を抑える :stream を使う。
    def initialize(drive_item:, current_user:, request:, action: :stream, external_share: nil, generator: nil)
      @drive_item = drive_item
      @current_user = current_user
      @request = request
      @action = action
      @external_share = external_share
      @generator = generator || PlaybackGenerator.new(drive_item:)
    end

    def call
      return failure(:not_found, "指定されたファイルが見つかりません") unless valid_original?

      generated = @generator.call
      return failure(generated.status, generated.error_message) unless generated.success?

      audit = DriveItemAccessLogs::Recorder.new(
        organization: @drive_item.organization,
        user: @current_user,
        external_share: @external_share,
        drive_item: @drive_item,
        action: @action,
        request: @request,
        metadata: { client_type: @external_share ? "external_share" : "web" }
      ).call
      return failure(:service_unavailable, audit.error_message) unless audit.success?

      cache_path = PlaybackCachePath.new(drive_item: @drive_item)
      Result.new(true, :ok, nil, {
        "X-Accel-Redirect" => cache_path.internal_uri,
        "Content-Type" => "audio/mp4",
        "Content-Disposition" => "inline",
        "ETag" => %Q("#{cache_path.etag}"),
        "Accept-Ranges" => "bytes",
        "X-Content-Type-Options" => "nosniff"
      })
    end

    private

    # cache が残っていても、Original を失った item は配信しない。
    def valid_original?
      @drive_item.file? &&
        DriveItem.valid_storage_key?(@drive_item.effective_storage_key) &&
        File.file?(@drive_item.absolute_storage_path)
    end

    def failure(status, message)
      Result.new(false, status, message, {})
    end
  end
end
