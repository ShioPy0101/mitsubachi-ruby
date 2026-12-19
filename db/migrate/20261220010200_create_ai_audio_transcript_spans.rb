class CreateAiAudioTranscriptSpans < ActiveRecord::Migration[8.1]
  def up
    add_column :ai_audio_jobs, :source_sha256, :string
    add_column :ai_audio_jobs, :source_duration_ms, :bigint
    add_column :ai_audio_analyses, :timed_spans_complete, :boolean, null: false, default: false
    create_table :ai_audio_transcript_spans do |t|
      t.references :ai_audio_analysis, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.integer :position, null: false
      t.integer :group_position
      t.bigint :start_ms, null: false
      t.bigint :end_ms, null: false
      t.text :raw_text, null: false
      t.text :corrected_text
      t.jsonb :source_ranges, null: false, default: []
      t.string :precision, null: false, default: "timed"
      t.timestamps
    end
    add_index :ai_audio_transcript_spans, [ :ai_audio_analysis_id, :position ], unique: true, name: "idx_audio_transcript_span_position"
    add_check_constraint :ai_audio_transcript_spans, "start_ms >= 0 AND end_ms > start_ms AND position > 0", name: "ai_audio_transcript_span_bounds"
    add_check_constraint :ai_audio_transcript_spans, "precision IN ('timed', 'estimated', 'legacy')", name: "ai_audio_transcript_span_precision"

    # 旧データで確認できた元音声の版・実長だけを引き継ぐ。欠落した長さを区間末尾から推定しない。
    execute <<~SQL
      UPDATE ai_audio_jobs SET source_sha256 = browser_vad->>'source_sha256'
      WHERE browser_vad->>'source_sha256' ~ '^[0-9a-f]{64}$';
      UPDATE ai_audio_jobs AS job SET source_sha256 = verified.sha
      FROM (
        SELECT segment.ai_audio_job_id AS job_id, min(analysis.source_sha256) AS sha
        FROM ai_audio_segments AS segment JOIN ai_audio_analyses AS analysis ON analysis.ai_audio_segment_id = segment.id
        GROUP BY segment.ai_audio_job_id HAVING count(DISTINCT analysis.source_sha256) = 1
      ) AS verified WHERE job.id = verified.job_id AND job.source_sha256 IS NULL
        AND job.processing_options->>'naming_only' = 'true' AND verified.sha ~ '^[0-9a-f]{64}$';
      UPDATE ai_audio_jobs AS job SET source_duration_ms = recorded.duration_ms
      FROM (
        SELECT DISTINCT ON (audio_job_id) audio_job_id, (details->>'source_duration_ms')::bigint AS duration_ms
        FROM ai_audit_events WHERE event = 'completed' AND operation = 'split'
          AND details->>'source_duration_ms' ~ '^[0-9]{1,10}$' ORDER BY audio_job_id, id DESC
      ) AS recorded WHERE job.id = recorded.audio_job_id AND recorded.duration_ms > 0;
      UPDATE ai_audio_jobs SET source_duration_ms = (browser_vad->>'duration_ms')::bigint
      WHERE source_duration_ms IS NULL AND browser_vad->>'duration_ms' ~ '^[0-9]{1,10}$';
      INSERT INTO ai_audio_transcript_spans (ai_audio_analysis_id, position, start_ms, end_ms, raw_text, source_ranges, precision, created_at, updated_at)
      SELECT analysis.id, span.ordinality, times.start_ms, times.end_ms, span.value->>'text',
        jsonb_build_array(jsonb_build_array(times.start_ms,times.end_ms)), 'legacy', CURRENT_TIMESTAMP, CURRENT_TIMESTAMP
      FROM ai_audio_analyses AS analysis JOIN ai_audio_segments AS segment ON segment.id = analysis.ai_audio_segment_id
      CROSS JOIN LATERAL jsonb_array_elements(CASE WHEN jsonb_typeof(analysis.transcription_segments) = 'array' THEN analysis.transcription_segments ELSE '[]'::jsonb END) WITH ORDINALITY AS span(value,ordinality)
      CROSS JOIN LATERAL (SELECT
        CASE WHEN jsonb_typeof(span.value->'start') = 'number' THEN segment.start_ms + round((span.value->>'start')::numeric * 1000)::bigint END AS start_ms,
        CASE WHEN jsonb_typeof(span.value->'end') = 'number' THEN segment.start_ms + round((span.value->>'end')::numeric * 1000)::bigint END AS end_ms) AS times
      WHERE analysis.transcription_state = 'succeeded' AND times.start_ms >= segment.start_ms AND times.end_ms > times.start_ms AND times.end_ms <= segment.end_ms
        AND jsonb_typeof(span.value->'text') = 'string' AND btrim(span.value->>'text') <> '';
    SQL
  end

  def down
    drop_table :ai_audio_transcript_spans
    remove_column :ai_audio_analyses, :timed_spans_complete
    remove_column :ai_audio_jobs, :source_duration_ms
    remove_column :ai_audio_jobs, :source_sha256
  end
end
