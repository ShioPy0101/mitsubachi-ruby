class CreateFeatureFlags < ActiveRecord::Migration[8.1]
  INITIAL_KEYS = %w[ai_material_management audio_material_upload audio_auto_split audio_transcription audio_search].freeze

  def up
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

    flag = Class.new(ActiveRecord::Base) { self.table_name = "feature_flags" }
    flag.insert_all!(INITIAL_KEYS.map { |key| { key: key } })
    # 開発ブランチの初期設定で許可された組織は、親フラグの明示的な許可として保存する。
    execute <<~SQL
      INSERT INTO organization_feature_flags (organization_id, feature_flag_id, enabled, created_at, updated_at)
      SELECT settings.organization_id, flags.id, TRUE, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP
      FROM ai_material_tenant_settings settings CROSS JOIN feature_flags flags
      WHERE settings.enabled = TRUE AND flags.key = 'ai_material_management'
    SQL
    remove_column :ai_material_tenant_settings, :enabled
  end

  def down
    add_column :ai_material_tenant_settings, :enabled, :boolean, default: false, null: false
    execute <<~SQL
      UPDATE ai_material_tenant_settings settings SET enabled = TRUE
      FROM organization_feature_flags overrides JOIN feature_flags flags ON flags.id = overrides.feature_flag_id
      WHERE overrides.organization_id = settings.organization_id AND overrides.enabled = TRUE
        AND flags.key = 'ai_material_management'
    SQL
    drop_table :organization_feature_flags
    drop_table :feature_flags
  end
end
