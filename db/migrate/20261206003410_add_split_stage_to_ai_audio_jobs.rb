class AddSplitStageToAiAudioJobs < ActiveRecord::Migration[8.1]
  def change
    add_column :ai_audio_jobs, :split_stage, :string
  end
end
