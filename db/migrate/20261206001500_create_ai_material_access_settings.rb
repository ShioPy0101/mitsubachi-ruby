class CreateAiMaterialAccessSettings < ActiveRecord::Migration[8.1]
  INITIAL_KEYS = %w[ai_material_management audio_material_upload audio_auto_split audio_transcription audio_search].freeze

  def up
    # 旧開発ブランチでは、同じ設定テーブルが異なる migration version や列構成で作成済みの場合がある。
    create_tenant_settings unless table_exists?(:ai_material_tenant_settings)
    create_membership_settings unless table_exists?(:ai_material_membership_settings)

    flag = Class.new(ActiveRecord::Base) { self.table_name = "feature_flags" }
    flag.insert_all(INITIAL_KEYS.map { |key| { key: key } }, unique_by: :key)
    flag.where(key: "ai_material_management", default_enabled: true).update_all(default_enabled: false)
  end

  def down
    # up が引き継いだ既存テーブルを、ロールバックで削除しない。
    raise ActiveRecord::IrreversibleMigration, "AI material settings may predate this migration"
  end

  private

  def create_tenant_settings
    create_table :ai_material_tenant_settings do |t|
      t.references :organization, null: false, foreign_key: true, index: { unique: true }
      t.boolean :analysis_paused, null: false, default: false
      t.timestamps
    end
  end

  def create_membership_settings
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
