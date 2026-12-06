class CreateAiMaterialAccessSettings < ActiveRecord::Migration[8.1]
  def change
    create_table :ai_material_tenant_settings do |t|
      t.references :organization, null: false, foreign_key: true, index: { unique: true }
      t.boolean :enabled, null: false, default: false
      t.boolean :analysis_paused, null: false, default: false
      t.timestamps
    end

    create_table :ai_material_membership_settings do |t|
      # 組織は所属レコードから一意に決まるため、別の組織 ID を受け付けない。
      t.references :organization_membership, null: false, foreign_key: true,
                   index: { unique: true, name: "idx_ai_material_settings_membership" }
      t.boolean :enabled, null: false, default: false
      t.boolean :can_upload, null: false, default: false
      t.boolean :can_split, null: false, default: false
      t.boolean :can_analyze, null: false, default: false
      t.timestamps
    end
  end
end
