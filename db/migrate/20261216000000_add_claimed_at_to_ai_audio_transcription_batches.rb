# When a worker last took each batch. The dispatcher serves the organization
# and member that waited longest since their previous turn. Nullable, so
# existing rows need no backfill and older worker code keeps working.
class AddClaimedAtToAiAudioTranscriptionBatches < ActiveRecord::Migration[8.1]
  def change
    add_column :ai_audio_transcription_batches, :claimed_at, :datetime
    add_index :ai_audio_transcription_batches, :claimed_at, name: "idx_audio_transcription_batch_claimed_at"
  end
end
