class AddAudioOrganizingSettings < ActiveRecord::Migration[8.1]
  def change
    add_column :ai_material_tenant_settings, :processing_options, :jsonb, default: {}, null: false
    add_column :ai_audio_jobs, :processing_options, :jsonb
    add_column :ai_audio_analyses, :transcribed_at, :datetime
    add_column :ai_audio_analyses, :summarized_at, :datetime
  end
end
