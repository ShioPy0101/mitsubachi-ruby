class RemoveAiMaterialMembershipSettings < ActiveRecord::Migration[8.1]
  def change
    drop_table :ai_material_membership_settings do |t|
      t.references :organization_membership, null: false, foreign_key: true,
        index: { unique: true, name: "idx_ai_material_settings_membership" }
      t.boolean :enabled, default: false, null: false
      t.boolean :can_upload, default: false, null: false
      t.boolean :can_split, default: false, null: false
      t.boolean :can_analyze, default: false, null: false
      t.timestamps
    end
  end
end
