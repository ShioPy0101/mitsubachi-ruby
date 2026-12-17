class CreateFeatureFlags < ActiveRecord::Migration[8.1]
  def change
    create_table :feature_flags do |t|
      t.string :key, limit: 64, null: false, index: { unique: true }
      t.boolean :default_enabled, null: false, default: false
      t.boolean :emergency_disabled, null: false, default: false
      t.timestamps
    end
    create_table :organization_feature_flags do |t|
      t.references :organization, null: false, foreign_key: true
      t.references :feature_flag, null: false, foreign_key: true
      t.boolean :enabled, null: false
      t.timestamps
      t.index %i[organization_id feature_flag_id], unique: true, name: "idx_org_feature_flags_unique"
    end
  end
end
