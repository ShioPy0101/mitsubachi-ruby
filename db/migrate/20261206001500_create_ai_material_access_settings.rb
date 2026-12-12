class CreateAiMaterialAccessSettings < ActiveRecord::Migration[8.1]
  def change
    create_table :ai_material_tenant_settings do |t|
      t.references :organization, null: false, foreign_key: true, index: { unique: true }
      t.boolean :analysis_paused, null: false, default: false
      t.jsonb :processing_options, default: {}, null: false
      t.bigint :cloud_audio_daily_ms
      t.bigint :cloud_audio_monthly_ms
      t.integer :summary_daily_requests
      t.integer :summary_monthly_requests
      t.timestamps
    end

    create_table :ai_material_membership_settings do |t|
      # The membership determines the organization, so no second tenant key is accepted.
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
