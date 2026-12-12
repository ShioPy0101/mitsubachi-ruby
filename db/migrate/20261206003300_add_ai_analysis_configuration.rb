class AddAiAnalysisConfiguration < ActiveRecord::Migration[8.1]
  def change
    change_table :ai_material_tenant_settings, bulk: true do |t|
      t.boolean :analysis_paused, null: false, default: false
      t.bigint :cloud_audio_daily_ms
      t.bigint :cloud_audio_monthly_ms
      t.integer :summary_daily_requests
      t.integer :summary_monthly_requests
    end

    add_column :ai_material_membership_settings, :can_analyze, :boolean, null: false, default: false
    add_column :ai_audit_events, :analysis_id, :bigint
    add_index :ai_audit_events, :analysis_id
  end
end
