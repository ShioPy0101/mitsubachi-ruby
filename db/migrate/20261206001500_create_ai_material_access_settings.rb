class CreateAiMaterialAccessSettings < ActiveRecord::Migration[8.1]
  INITIAL_KEYS = %w[ai_material_management audio_material_upload audio_auto_split audio_transcription audio_search].freeze

  def up
    create_settings_tables unless legacy_settings_tables?

    flag = Class.new(ActiveRecord::Base) { self.table_name = "feature_flags" }
    flag.insert_all(INITIAL_KEYS.map { |key| { key: key } }, unique_by: :key)
    flag.where(key: "ai_material_management", default_enabled: true).update_all(default_enabled: false)
  end

  def down
    return if legacy_settings_tables?

    drop_table :ai_material_membership_settings
    drop_table :ai_material_tenant_settings
  end

  private

  def legacy_settings_tables?
    # The original combined development branch already created both settings tables.
    column_exists?(:ai_material_tenant_settings, :enabled) && table_exists?(:ai_material_membership_settings)
  end

  def create_settings_tables
    create_table :ai_material_tenant_settings do |t|
      t.references :organization, null: false, foreign_key: true, index: { unique: true }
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
