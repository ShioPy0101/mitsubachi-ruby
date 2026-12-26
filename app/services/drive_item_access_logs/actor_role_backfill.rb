module DriveItemAccessLogs
  # 権限を保存する前のアクセス履歴のうち、操作履歴から当時 system_admin だったと分かるものだけに印を付ける。
  #
  # 根拠にするのは user.updated に残る role 変更の前後の値だけとし、現在の users.role は参照しない。
  # 「system_admin への変更」と「次の role 変更の変更前が system_admin」の両方がそろう期間だけを対象とする。
  # 次の変更が無い期間は、操作履歴に残らない変更（コンソール等）を否定できないため不明のまま残す。
  class ActorRoleBackfill
    # 操作履歴は role の更新後に記録されるため、降格から記録までのアクセスを誤って含めないよう終端に1分の余裕を取る。
    PROVEN_ACCESS = <<~SQL.squish.freeze
      EXISTS (
        SELECT 1
        FROM (
          SELECT target_id, occurred_at AS started_at, change_set -> 'role' ->> 1 AS role,
                 LEAD(occurred_at) OVER changes AS ended_at,
                 LEAD(change_set -> 'role' ->> 0) OVER changes AS role_at_end
          FROM operation_logs
          WHERE operation_type = 'user.updated' AND target_type = 'User' AND result = 'success'
            AND change_set -> 'role' IS NOT NULL
          WINDOW changes AS (PARTITION BY target_id ORDER BY occurred_at, id)
        ) periods
        WHERE periods.target_id = drive_item_access_logs.user_id
          AND periods.role = 'system_admin' AND periods.role_at_end = 'system_admin'
          AND drive_item_access_logs.occurred_at > periods.started_at
          AND drive_item_access_logs.occurred_at < periods.ended_at - INTERVAL '1 minute'
      )
    SQL

    # @param dry_run [Boolean] true なら件数だけを返し、履歴を変更しない
    # @return [Hash] 判定できた件数と、不明のまま残る利用者アクセスの件数
    def call(dry_run: true)
      unknown = DriveItemAccessLog.where(actor_kind: "user", actor_system_admin: nil)
      proven = unknown.where(PROVEN_ACCESS)
      proven_count = proven.count
      unknown_count = unknown.count - proven_count
      proven.in_batches { |batch| batch.update_all(actor_system_admin: true) } unless dry_run

      { system_admin: proven_count, unknown: unknown_count }
    end
  end
end
