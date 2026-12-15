# A queued analysis can wait for a provider quota to recover. It is claimed
# again at available_at; NULL means now. Nullable, so existing rows need no
# backfill and older application code keeps working.
class AddAvailableAtToAiAudioAnalyses < ActiveRecord::Migration[8.1]
  def change
    add_column :ai_audio_analyses, :available_at, :datetime
  end
end
