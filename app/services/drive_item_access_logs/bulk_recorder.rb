module DriveItemAccessLogs
  # ZIP など複数ファイルを 1 回のレスポンスで配信する操作の監査ログを一括保存する。
  #
  # 1 操作で複数 DriveItem が含まれるため、同じ batch_id を付けて後から「どの配信に含まれたか」を
  # 追跡できるようにする。insert_all! を使うのは、監査対象が多い共有フォルダでもレスポンス直前の
  # ログ保存で過度に待たせないため。
  class BulkRecorder
    def initialize(organization:, drive_items:, action:, request:, user: nil, external_share: nil, metadata: {})
      @organization = organization
      @drive_items = drive_items
      @action = action.to_s
      @request = request
      @user = user
      @external_share = external_share
      @metadata = metadata
    end

    # @return [Recorder::Result] 失敗時は配信を始めてはならない。単一ファイルの Recorder と同じ型で返し、
    #   どちらの入口も「記録できなければ配信しない」判定を同じ形で書けるようにする。
    def call
      now = Time.current
      batch_id = @metadata[:batch_id].presence || @request.request_id.to_s
      rows = @drive_items.map do |drive_item|
        {
          actor_kind: actor_kind,
          actor_system_admin: actor_system_admin?,
          organization_id: @organization.id,
          user_id: @user&.id,
          external_share_id: @external_share&.id,
          drive_item_id: drive_item.id,
          action: @action,
          occurred_at: now,
          ip_address: @request.remote_ip,
          user_agent: @request.user_agent.to_s,
          request_id: @request.request_id.to_s,
          batch_id: batch_id,
          metadata: file_metadata(drive_item).merge(@metadata.except(:batch_id)),
          created_at: now,
          updated_at: now
        }
      end
      DriveItemAccessLog.insert_all!(rows) if rows.any?
      Recorder::Result.success
    rescue StandardError => error
      Rails.logger.error(
        "[drive_item_access_logs.bulk_recorder] failed organization_id=#{@organization.id} action=#{@action} " \
        "request_id=#{@request.request_id} error=#{error.class}: #{error.message}"
      )
      Recorder::Result.failure("ファイルアクセス履歴の保存に失敗しました")
    end

    private

    def actor_kind
      return "user" if @user.present?
      return "external_share" if @external_share.present?

      "anonymous"
    end

    # users.role は後から変わるため、履歴の公開範囲を決める権限はアクセス時点の値を保存する。
    def actor_system_admin?
      @user.present? && @user.system_admin?
    end

    def file_metadata(drive_item)
      {
        filename: drive_item.filename,
        file_hash: drive_item.file_hash,
        file_size: drive_item.file_size,
        content_type: drive_item.content_type
      }
    end
  end
end
