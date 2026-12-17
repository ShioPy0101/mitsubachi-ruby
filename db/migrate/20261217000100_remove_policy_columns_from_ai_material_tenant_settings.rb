# AI利用ポリシーへ移した組織ごとの旧設定を削除する（二重管理の解消）。
# 前のリリースで、全サーバーがポリシーから読み、旧列を ignored_columns にしている。
# 旧設定の値は、ポリシーへ移したときに ai_audit_events（policy_migrated）へ残している。
class RemovePolicyColumnsFromAiMaterialTenantSettings < ActiveRecord::Migration[8.1]
  POLICY_KEYS = %w[enabled transcription gemini].freeze

  def up
    remove_check_constraint :ai_material_tenant_settings, name: "ai_material_tenant_cloud_transcription_provider"
    remove_column :ai_material_tenant_settings, :analysis_paused
    remove_column :ai_material_tenant_settings, :cloud_transcription_provider
    remove_column :ai_material_tenant_settings, :cloud_audio_daily_ms
    remove_column :ai_material_tenant_settings, :cloud_audio_monthly_ms
    remove_column :ai_material_tenant_settings, :summary_daily_requests
    remove_column :ai_material_tenant_settings, :summary_monthly_requests
    execute <<~SQL
      UPDATE ai_material_tenant_settings
      SET processing_options = processing_options #{POLICY_KEYS.map { |key| "- #{connection.quote(key)}" }.join(" ")}, updated_at = now()
      WHERE processing_options ?| ARRAY[#{POLICY_KEYS.map { |key| connection.quote(key) }.join(", ")}]
    SQL
    # 調整値を持たない行は既定値と同じなので残さない。
    execute "DELETE FROM ai_material_tenant_settings WHERE processing_options = '{}'::jsonb"
  end

  # 列は戻すが、値は戻らない（ポリシーが正）。
  def down
    add_column :ai_material_tenant_settings, :analysis_paused, :boolean, default: false, null: false
    add_column :ai_material_tenant_settings, :cloud_transcription_provider, :string, default: "whisper", null: false
    add_column :ai_material_tenant_settings, :cloud_audio_daily_ms, :bigint
    add_column :ai_material_tenant_settings, :cloud_audio_monthly_ms, :bigint
    add_column :ai_material_tenant_settings, :summary_daily_requests, :integer
    add_column :ai_material_tenant_settings, :summary_monthly_requests, :integer
    add_check_constraint :ai_material_tenant_settings, "cloud_transcription_provider IN ('whisper', 'gemini_transcribe')",
      name: "ai_material_tenant_cloud_transcription_provider"
  end
end
