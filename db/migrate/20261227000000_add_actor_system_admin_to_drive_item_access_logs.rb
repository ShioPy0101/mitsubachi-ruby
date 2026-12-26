class AddActorSystemAdminToDriveItemAccessLogs < ActiveRecord::Migration[8.1]
  # アクセス時点で system_admin だったかを残す。既存行の権限はこの表から分からないため、
  # default も現在の users.role による補完も行わず、NULL（不明）のままにする。
  def change
    add_column :drive_item_access_logs, :actor_system_admin, :boolean
  end
end
