class AddTenantKeyToDriveItems < ActiveRecord::Migration[8.1]
  # drive_item_tags が (drive_item_id, organization_id) の複合外部キーで参照し、別組織のタグ付けを DB で拒否するためのキー。
  # drive_items は大きいため、作成中もアップロードを止めない。
  disable_ddl_transaction!

  def change
    add_index :drive_items, %i[id organization_id], unique: true, name: "idx_drive_items_tenant", algorithm: :concurrently
  end
end
