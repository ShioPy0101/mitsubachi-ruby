class CreateTags < ActiveRecord::Migration[8.1]
  # 組織ごとの汎用タグと、ファイルへの付与。どの分野のタグかは持たない。
  #
  # 利用者の操作を、後から動く自動処理が打ち消さないように、2つの印を残す。
  #   tags.deleted_at / origin_name: 削除・改名したタグを、自動処理が元の名前で作り直さない。
  #   drive_item_tags.removed_at: 利用者が外したタグを、自動処理が同じファイルに付け直さない。
  def change
    create_table :tags do |t|
      t.references :organization, null: false, foreign_key: true, index: false
      t.string :name, null: false
      t.string :normalized_name, null: false
      # 自動処理が作ったときの名前（正規化済み）。改名しても変えず、同じ候補を同じタグに結び付ける。
      t.string :origin_name
      t.datetime :deleted_at
      t.timestamps
    end
    add_index :tags, %i[organization_id normalized_name], unique: true, where: "deleted_at IS NULL", name: "idx_active_tags_name"
    add_index :tags, %i[organization_id origin_name], unique: true, name: "idx_tags_origin_name"
    add_index :tags, %i[id organization_id], unique: true, name: "idx_tags_tenant"

    create_table :drive_item_tags do |t|
      t.references :organization, null: false, foreign_key: true, index: false
      t.bigint :drive_item_id, null: false
      t.bigint :tag_id, null: false
      t.string :source, null: false
      t.references :created_by_user, foreign_key: { to_table: :users, on_delete: :nullify }
      t.datetime :removed_at
      t.timestamps
      t.check_constraint "source IN ('manual', 'automatic')", name: "drive_item_tags_source"
    end
    add_index :drive_item_tags, %i[drive_item_id tag_id], unique: true, name: "idx_drive_item_tags_pair"
    add_index :drive_item_tags, %i[tag_id drive_item_id], where: "removed_at IS NULL", name: "idx_visible_drive_item_tags_by_tag"
    # 付与・ファイル・タグの組織が食い違う行を作れないようにする。
    add_foreign_key :drive_item_tags, :drive_items, column: %i[drive_item_id organization_id], primary_key: %i[id organization_id]
    add_foreign_key :drive_item_tags, :tags, column: %i[tag_id organization_id], primary_key: %i[id organization_id]
  end
end
