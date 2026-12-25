class AddStorageUsageIndexToDriveItems < ActiveRecord::Migration[8.1]
  # 上限のあるテナントでは保存のたびに使用量を合計するので、索引だけで合計できるようにする。
  # drive_items は大きいため、作成中もアップロードを止めない。
  disable_ddl_transaction!

  def change
    add_index :drive_items, %i[organization_id file_size], where: "purged_at IS NULL AND item_type = 0",
      name: "index_drive_items_on_storage_usage", algorithm: :concurrently
  end
end
