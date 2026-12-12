class CreateAiAudioAnalyses < ActiveRecord::Migration[8.1]
  def change
    create_table :ai_audio_analyses do |t|
      t.references :ai_audio_segment, null: false, foreign_key: true, index: { unique: true }
      t.string :source_sha256, null: false
      t.string :transcription_state, null: false, default: "idle"
      t.string :summary_state, null: false, default: "idle"
      t.string :transcription_method
      t.string :transcription_model
      t.string :language
      t.text :transcription
      t.jsonb :summary
      t.string :summary_model
      t.string :error_code
      t.boolean :correction_requested, null: false, default: false
      t.jsonb :transcription_segments
      t.datetime :transcribed_at
      t.datetime :summarized_at
      t.uuid :lease_token
      t.datetime :lease_expires_at
      t.timestamps
      t.index %i[transcription_state id]
      t.index %i[summary_state id]
      t.check_constraint "transcription_state IN ('idle', 'queued', 'running', 'succeeded', 'failed')", name: "ai_audio_analyses_transcription_state"
      t.check_constraint "summary_state IN ('idle', 'queued', 'running', 'succeeded', 'failed')", name: "ai_audio_analyses_summary_state"
    end

    create_table :ai_audio_analysis_usages do |t|
      t.references :ai_audio_analysis, null: false, foreign_key: true
      t.references :organization, null: false, foreign_key: true, index: false
      t.references :organization_membership, null: false, foreign_key: true, index: false
      t.string :operation, null: false
      t.string :model, null: false
      t.string :state, null: false
      t.bigint :audio_ms, null: false, default: 0
      t.integer :request_count, null: false
      t.bigint :estimated_neurons
      t.bigint :estimated_cost_micro_usd, null: false
      t.timestamps
      t.index %i[organization_id created_at], name: "idx_audio_analysis_usage_org_time"
      t.index %i[organization_membership_id created_at], name: "idx_audio_analysis_usage_membership_time"
      t.index :created_at
      t.check_constraint "state IN ('reserved', 'consumed', 'released', 'unknown')", name: "ai_audio_analysis_usages_state"
    end

  end
end
