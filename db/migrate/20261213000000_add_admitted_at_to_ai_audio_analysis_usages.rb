class AddAdmittedAtToAiAudioAnalysisUsages < ActiveRecord::Migration[8.1]
  def change
    add_column :ai_audio_analysis_usages, :admitted_at, :datetime
    add_index :ai_audio_analysis_usages, "COALESCE(admitted_at, created_at)", name: "index_ai_audio_analysis_usages_on_accounting_time"
  end
end
