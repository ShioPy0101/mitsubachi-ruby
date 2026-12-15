class AddCloudTranscriptionBatches < ActiveRecord::Migration[8.1]
  def change
    change_table :ai_audio_jobs do |table|
      table.string :cloud_transcription_provider, default: "whisper", null: false
      table.check_constraint "cloud_transcription_provider IN ('whisper', 'gemini_transcribe')",
        name: "ai_audio_jobs_cloud_transcription_provider"
    end
    change_table :ai_material_tenant_settings do |table|
      table.string :cloud_transcription_provider, default: "whisper", null: false
      table.check_constraint "cloud_transcription_provider IN ('whisper', 'gemini_transcribe')",
        name: "ai_material_tenant_cloud_transcription_provider"
    end

    create_table :ai_audio_transcription_batches do |table|
      table.references :ai_audio_job, null: false, foreign_key: true, index: false
      table.integer :position, null: false
      table.integer :duration_ms, null: false
      table.jsonb :parts, null: false
      table.jsonb :results
      table.string :state, null: false, default: "queued"
      table.uuid :lease_token
      table.datetime :lease_expires_at
      table.datetime :available_at, null: false
      table.datetime :quota_wait_started_at
      table.integer :attempts, default: 0, null: false
      table.bigint :quota_wait_ms, default: 0, null: false
      table.boolean :retryable, default: true, null: false
      table.timestamps

      table.index [ :ai_audio_job_id, :position ], unique: true, name: "idx_audio_transcription_batch_position"
      table.index [ :state, :available_at ], name: "idx_audio_transcription_batch_ready"
      table.check_constraint "position > 0 AND duration_ms > 0 AND duration_ms < 3600000 AND attempts >= 0 AND quota_wait_ms >= 0",
        name: "ai_audio_transcription_batch_bounds"
      table.check_constraint "state IN ('queued', 'running', 'quota_waiting', 'completed', 'failed')",
        name: "ai_audio_transcription_batch_state"
    end
  end
end
