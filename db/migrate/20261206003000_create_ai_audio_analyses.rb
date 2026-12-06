class CreateAiAudioAnalyses < ActiveRecord::Migration[8.1]
  INITIAL_KEYS = %w[audio_material_management audio_browser_transcription audio_cloud_transcription audio_ai_summary].freeze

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

    %i[ai_material_tenant_settings ai_material_membership_settings].each do |table|
      add_column table, :cloud_audio_daily_ms, :bigint
      add_column table, :cloud_audio_monthly_ms, :bigint
      add_column table, :summary_daily_requests, :integer
      add_column table, :summary_monthly_requests, :integer
    end

    reversible do |direction|
      direction.up do
        flag = Class.new(ActiveRecord::Base) { self.table_name = "feature_flags" }
        flag.insert_all(INITIAL_KEYS.map { |key| { key: key } }, unique_by: :key)
      end
    end
  end
end
