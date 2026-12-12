class CreateAiAudioJobs < ActiveRecord::Migration[8.1]
  def change
    create_table :ai_audio_jobs do |t|
      t.references :organization, null: false, foreign_key: true
      t.references :organization_membership, null: false, foreign_key: true
      t.references :source, null: false, foreign_key: { to_table: :drive_items }
      t.references :destination, foreign_key: { to_table: :drive_items }
      t.references :output_folder, foreign_key: { to_table: :drive_items }
      t.uuid :submission_id, null: false
      t.string :state, default: "queued", null: false
      t.uuid :lease_token
      t.datetime :lease_expires_at
      t.string :error_code
      t.jsonb :browser_vad
      t.jsonb :processing_options
      t.string :split_stage
      t.timestamps
      t.index %i[organization_membership_id submission_id source_id], unique: true, name: "idx_ai_audio_job_request"
      t.index %i[state id]
      t.check_constraint "state IN ('queued', 'running', 'completed', 'failed')", name: "ai_audio_jobs_state"
    end

    create_table :ai_audio_segments do |t|
      t.references :ai_audio_job, null: false, foreign_key: true
      t.references :drive_item, null: false, foreign_key: true
      t.integer :position, null: false
      t.bigint :start_ms, null: false
      t.bigint :end_ms, null: false
      t.timestamps
      t.index %i[ai_audio_job_id position], unique: true
      t.check_constraint "start_ms >= 0 AND end_ms > start_ms AND position >= 1", name: "ai_audio_segments_interval"
    end
  end
end
