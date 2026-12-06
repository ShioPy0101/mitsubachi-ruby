class AddTranscriptionSegmentsToAiAudioAnalyses < ActiveRecord::Migration[8.1]
  def change
    add_column :ai_audio_analyses, :transcription_segments, :jsonb
  end
end
