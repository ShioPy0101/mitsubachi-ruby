class AddBrowserVadToAiAudioJobs < ActiveRecord::Migration[8.1]
  def change
    add_column :ai_audio_jobs, :browser_vad, :jsonb

    reversible do |direction|
      direction.up do
        flag = Class.new(ActiveRecord::Base) { self.table_name = "feature_flags" }
        flag.insert_all([ { key: "audio_browser_vad", default_enabled: false } ], unique_by: :key)
      end
    end
  end
end
