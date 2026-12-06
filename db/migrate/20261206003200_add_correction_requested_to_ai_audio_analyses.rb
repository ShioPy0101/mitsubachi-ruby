class AddCorrectionRequestedToAiAudioAnalyses < ActiveRecord::Migration[8.1]
  def change
    add_column :ai_audio_analyses, :correction_requested, :boolean, null: false, default: false
  end
end
