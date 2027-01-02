# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2027_01_02_030000) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "ai_audio_analyses", force: :cascade do |t|
    t.boolean "allocation_wait", default: false, null: false
    t.bigint "ai_audio_segment_id", null: false
    t.string "source_sha256", null: false
    t.string "transcription_state", default: "idle", null: false
    t.string "summary_state", default: "idle", null: false
    t.string "transcription_method"
    t.string "transcription_model"
    t.string "language"
    t.text "transcription"
    t.jsonb "summary"
    t.string "summary_model"
    t.string "error_code"
    t.uuid "lease_token"
    t.datetime "lease_expires_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "correction_requested", default: false, null: false
    t.jsonb "transcription_segments"
    t.datetime "transcribed_at"
    t.datetime "summarized_at"
    t.datetime "available_at"
    t.jsonb "retained_response"
    t.text "text_model_transcription"
    t.index [ "ai_audio_segment_id" ], name: "index_ai_audio_analyses_on_ai_audio_segment_id", unique: true
    t.index [ "summary_state", "id" ], name: "index_ai_audio_analyses_on_summary_state_and_id"
    t.index [ "transcription_state", "id" ], name: "index_ai_audio_analyses_on_transcription_state_and_id"
    t.check_constraint "summary_state::text = ANY (ARRAY['idle'::character varying, 'queued'::character varying, 'running'::character varying, 'succeeded'::character varying, 'failed'::character varying]::text[])", name: "ai_audio_analyses_summary_state"
    t.check_constraint "transcription_state::text = ANY (ARRAY['idle'::character varying, 'queued'::character varying, 'running'::character varying, 'succeeded'::character varying, 'failed'::character varying]::text[])", name: "ai_audio_analyses_transcription_state"
  end

  create_table "ai_audio_analysis_usages", force: :cascade do |t|
    t.bigint "ai_audio_analysis_id", null: false
    t.bigint "organization_id", null: false
    t.bigint "organization_membership_id", null: false
    t.string "operation", null: false
    t.string "model", null: false
    t.string "state", null: false
    t.bigint "audio_ms", default: 0, null: false
    t.integer "request_count", null: false
    t.bigint "estimated_neurons"
    t.bigint "estimated_cost_micro_usd", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "admitted_at"
    t.boolean "refund_on_failure", default: true, null: false
    t.bigint "merged_from_id"
    t.index "COALESCE(admitted_at, created_at)", name: "index_ai_audio_analysis_usages_on_accounting_time"
    t.index [ "ai_audio_analysis_id" ], name: "index_ai_audio_analysis_usages_on_ai_audio_analysis_id"
    t.index [ "created_at" ], name: "index_ai_audio_analysis_usages_on_created_at"
    t.index [ "organization_id", "created_at" ], name: "idx_audio_analysis_usage_org_time"
    t.index "organization_id, operation, COALESCE(admitted_at, created_at)", name: "idx_ai_usage_org_operation_accounting", where: "((state)::text = ANY ((ARRAY['reserved'::character varying, 'consumed'::character varying, 'unknown'::character varying])::text[]))"
    t.index [ "organization_membership_id", "created_at" ], name: "idx_audio_analysis_usage_membership_time"
    t.check_constraint "state::text = ANY (ARRAY['reserved'::character varying, 'consumed'::character varying, 'released'::character varying, 'unknown'::character varying]::text[])", name: "ai_audio_analysis_usages_state"
  end

  create_table "ai_audio_export_requests", force: :cascade do |t|
    t.bigint "ai_audio_job_id", null: false
    t.bigint "user_id", null: false
    t.string "token_digest", null: false
    t.jsonb "ranges", null: false
    t.integer "selected_count", null: false
    t.datetime "expires_at", null: false
    t.datetime "authorized_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.float "gain_db", default: 0.0, null: false
    t.string "authorized_ip_address"
    t.text "authorized_user_agent"
    t.string "authorized_request_id"
    t.string "channel_output", default: "source", null: false
    t.string "channel_use", default: "both", null: false
    t.index [ "ai_audio_job_id" ], name: "index_ai_audio_export_requests_on_ai_audio_job_id"
    t.index [ "expires_at" ], name: "index_ai_audio_export_requests_on_expires_at"
    t.index [ "token_digest" ], name: "index_ai_audio_export_requests_on_token_digest", unique: true
    t.index [ "user_id" ], name: "index_ai_audio_export_requests_on_user_id"
    t.check_constraint "(channel_output::text = ANY (ARRAY['source'::character varying, 'mono'::character varying, 'stereo'::character varying]::text[])) AND (channel_use::text = ANY (ARRAY['both'::character varying, 'left'::character varying, 'right'::character varying]::text[])) AND (channel_output::text <> 'source'::text OR channel_use::text = 'both'::text)", name: "ai_audio_export_request_channels"
    t.check_constraint "gain_db >= '-30'::integer::double precision AND gain_db <= 30::double precision", name: "ai_audio_export_request_gain"
  end


  create_table "ai_audio_jobs", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "destination_id"
    t.string "error_code"
    t.datetime "lease_expires_at"
    t.uuid "lease_token"
    t.bigint "organization_id", null: false
    t.bigint "organization_membership_id", null: false
    t.bigint "output_folder_id"
    t.bigint "source_id", null: false
    t.string "state", default: "queued", null: false
    t.uuid "submission_id", null: false
    t.datetime "updated_at", null: false
    t.jsonb "browser_vad"
    t.jsonb "processing_options"
    t.string "split_stage"
    t.string "cloud_transcription_provider", default: "whisper", null: false
    t.jsonb "split_limits"
    t.string "source_sha256"
    t.bigint "source_duration_ms"
    t.bigint "ai_audio_submission_id"
    t.string "material_phase"
    t.jsonb "boundary_review"
    t.index [ "ai_audio_submission_id" ], name: "index_ai_audio_jobs_on_ai_audio_submission_id"
    t.index [ "destination_id" ], name: "index_ai_audio_jobs_on_destination_id"
    t.index [ "id" ], name: "idx_ai_audio_jobs_material_pending", where: "((material_phase)::text = ANY ((ARRAY['transcribing'::character varying, 'finalizing'::character varying])::text[]))"
    t.index [ "organization_id" ], name: "index_ai_audio_jobs_on_organization_id"
    t.index [ "organization_membership_id", "submission_id", "source_id" ], name: "idx_ai_audio_job_request", unique: true
    t.index [ "organization_membership_id" ], name: "index_ai_audio_jobs_on_organization_membership_id"
    t.index [ "output_folder_id" ], name: "index_ai_audio_jobs_on_output_folder_id"
    t.index [ "source_id" ], name: "index_ai_audio_jobs_on_source_id"
    t.index [ "state", "id" ], name: "index_ai_audio_jobs_on_state_and_id"
    t.check_constraint "cloud_transcription_provider::text = ANY (ARRAY['whisper'::character varying, 'gemini_transcribe'::character varying]::text[])", name: "ai_audio_jobs_cloud_transcription_provider"
    t.check_constraint "material_phase IS NULL OR (material_phase::text = ANY (ARRAY['candidates'::character varying, 'transcribing'::character varying, 'finalizing'::character varying, 'finalized'::character varying]::text[]))", name: "ai_audio_jobs_material_phase"
    t.check_constraint "state::text = ANY (ARRAY['queued'::character varying, 'running'::character varying, 'completed'::character varying, 'failed'::character varying]::text[])", name: "ai_audio_jobs_state"
  end

  create_table "ai_audio_segments", force: :cascade do |t|
    t.bigint "ai_audio_job_id", null: false
    t.datetime "created_at", null: false
    t.bigint "drive_item_id", null: false
    t.bigint "end_ms", null: false
    t.integer "position", null: false
    t.jsonb "recognition_ranges"
    t.bigint "start_ms", null: false
    t.datetime "updated_at", null: false
    t.boolean "may_continue"
    t.bigint "silence_before_ms"
    t.index [ "ai_audio_job_id", "position" ], name: "index_ai_audio_segments_on_ai_audio_job_id_and_position", unique: true
    t.index [ "ai_audio_job_id" ], name: "index_ai_audio_segments_on_ai_audio_job_id"
    t.index [ "drive_item_id" ], name: "index_ai_audio_segments_on_drive_item_id"
    t.check_constraint "start_ms >= 0 AND end_ms > start_ms AND \"position\" >= 1", name: "ai_audio_segments_interval"
  end

  create_table "ai_audio_submissions", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "organization_membership_id", null: false
    t.uuid "submission_id", null: false
    t.string "processing_mode", null: false
    t.datetime "started_at", null: false
    t.integer "request_max_audio_ms"
    t.integer "request_max_recordings"
    t.integer "preparation_timeout_ms"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "refund_on_failure", default: true, null: false
    t.jsonb "requested_settings"
    t.jsonb "policy_snapshot"
    t.datetime "completion_notified_at"
    t.index [ "id", "organization_id" ], name: "idx_ai_audio_submission_tenant", unique: true
    t.index [ "organization_id", "processing_mode", "started_at" ], name: "idx_ai_audio_submission_daily_count"
    t.index [ "organization_membership_id", "submission_id" ], name: "idx_ai_audio_submission_request", unique: true
    t.index [ "started_at" ], name: "idx_ai_audio_submission_unnotified", where: "(completion_notified_at IS NULL)"
    t.check_constraint "processing_mode::text <> 'batch'::text OR num_nonnulls(request_max_audio_ms, request_max_recordings, preparation_timeout_ms) = 3", name: "ai_audio_submissions_batch_settings"
    t.check_constraint "processing_mode::text = ANY (ARRAY['drive'::character varying, 'batch'::character varying]::text[])", name: "ai_audio_submissions_processing_mode"
  end

  create_table "ai_audio_transcript_edits", force: :cascade do |t|
    t.bigint "ai_audio_job_id", null: false
    t.bigint "first_word_id", null: false
    t.bigint "last_word_id", null: false
    t.text "original_text", null: false
    t.bigint "original_start_ms", null: false
    t.bigint "original_end_ms", null: false
    t.integer "original_word_count", null: false
    t.integer "head_number", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index [ "ai_audio_job_id", "first_word_id", "last_word_id" ], name: "idx_audio_transcript_edit_words", unique: true
    t.check_constraint "original_start_ms >= 0 AND original_end_ms >= original_start_ms AND original_word_count > 0 AND head_number >= 0", name: "ai_audio_transcript_edit_bounds"
  end

  create_table "ai_audio_transcript_revisions", force: :cascade do |t|
    t.bigint "ai_audio_transcript_edit_id", null: false
    t.integer "number", null: false
    t.integer "parent_number", null: false
    t.text "text", null: false
    t.bigint "user_id"
    t.integer "restored_from_number"
    t.datetime "created_at", null: false
    t.index [ "ai_audio_transcript_edit_id", "number" ], name: "idx_audio_transcript_revision_number", unique: true
    t.index [ "user_id" ], name: "index_ai_audio_transcript_revisions_on_user_id"
    t.check_constraint "number > 0 AND parent_number = (number - 1) AND (restored_from_number IS NULL OR restored_from_number >= 0 AND restored_from_number <= (number - 1))", name: "ai_audio_transcript_revision_order"
  end

  create_table "ai_audio_transcript_sentences", force: :cascade do |t|
    t.bigint "ai_audio_job_id", null: false
    t.integer "position", null: false
    t.text "text", null: false
    t.bigint "start_ms", null: false
    t.bigint "end_ms", null: false
    t.boolean "precise", null: false
    t.string "start_basis", null: false
    t.integer "word_count", null: false
    t.index [ "ai_audio_job_id", "position" ], name: "idx_audio_transcript_sentence_position", unique: true
    t.check_constraint "\"position\" > 0 AND start_ms >= 0 AND end_ms >= start_ms AND word_count > 0", name: "ai_audio_transcript_sentence_bounds"
    t.check_constraint "start_basis::text = ANY (ARRAY['first'::character varying, 'review'::character varying, 'punctuation'::character varying, 'limit'::character varying, 'gap'::character varying]::text[])", name: "ai_audio_transcript_sentence_basis"
  end

  create_table "ai_audio_transcript_words", force: :cascade do |t|
    t.bigint "ai_audio_job_id", null: false
    t.bigint "ai_audio_transcription_batch_id"
    t.bigint "ai_audio_analysis_id"
    t.bigint "origin_ms", null: false
    t.integer "position", null: false
    t.text "text", null: false
    t.string "language"
    t.bigint "provider_start_ms"
    t.bigint "provider_end_ms"
    t.boolean "timing_unreadable", default: false, null: false
    t.string "timing", null: false
    t.string "time_basis", null: false
    t.bigint "start_ms"
    t.bigint "end_ms"
    t.bigint "bound_start_ms", null: false
    t.bigint "bound_end_ms", null: false
    t.bigint "ai_audio_segment_id"
    t.string "attribution"
    t.bigint "group_leader_id"
    t.text "corrected_text"
    t.boolean "review_start"
    t.integer "sentence_position"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index [ "ai_audio_analysis_id" ], name: "idx_audio_transcript_word_analysis"
    t.index [ "ai_audio_job_id", "origin_ms", "position" ], name: "idx_audio_transcript_word_order", unique: true
    t.index [ "ai_audio_job_id", "sentence_position" ], name: "idx_audio_transcript_word_sentence"
    t.index [ "ai_audio_segment_id" ], name: "idx_audio_transcript_word_segment"
    t.index [ "ai_audio_transcription_batch_id" ], name: "idx_audio_transcript_word_batch"
    t.check_constraint "(ai_audio_segment_id IS NULL) = (attribution IS NULL) AND (attribution IS NULL OR (attribution::text = ANY (ARRAY['producer'::character varying, 'time'::character varying, 'bounds'::character varying]::text[])))", name: "ai_audio_transcript_word_attribution"
    t.check_constraint "(start_ms IS NULL OR start_ms >= 0) AND (end_ms IS NULL OR start_ms IS NOT NULL AND end_ms >= start_ms) AND bound_start_ms >= 0 AND bound_end_ms >= bound_start_ms AND (timing::text = 'timed'::text) = (start_ms IS NOT NULL)", name: "ai_audio_transcript_word_times"
    t.check_constraint "\"position\" > 0 AND origin_ms >= 0", name: "ai_audio_transcript_word_order"
    t.check_constraint "num_nonnulls(ai_audio_transcription_batch_id, ai_audio_analysis_id) = 1", name: "ai_audio_transcript_word_producer"
    t.check_constraint "time_basis::text = ANY (ARRAY['provider'::character varying, 'reported'::character varying, 'legacy'::character varying]::text[])", name: "ai_audio_transcript_word_time_basis"
    t.check_constraint "timing::text = ANY (ARRAY['timed'::character varying, 'unordered'::character varying, 'outside'::character varying, 'untimed'::character varying]::text[])", name: "ai_audio_transcript_word_timing"
  end

  create_table "ai_audio_transcription_batches", force: :cascade do |t|
    t.boolean "allocation_wait", default: false, null: false
    t.bigint "ai_audio_job_id", null: false
    t.integer "attempts", default: 0, null: false
    t.datetime "available_at", null: false
    t.datetime "claimed_at"
    t.datetime "created_at", null: false
    t.integer "duration_ms", null: false
    t.datetime "lease_expires_at"
    t.uuid "lease_token"
    t.jsonb "parts", null: false
    t.integer "position", null: false
    t.bigint "quota_wait_ms", default: 0, null: false
    t.datetime "quota_wait_started_at"
    t.jsonb "results"
    t.boolean "retryable", default: true, null: false
    t.string "state", default: "queued", null: false
    t.datetime "updated_at", null: false
    t.bigint "segment_ids", default: [], null: false, array: true
    t.boolean "exclusive", default: false, null: false
    t.bigint "ai_audio_transcription_request_id"
    t.datetime "permitted_at"
    t.integer "dispatch_group"
    t.index [ "ai_audio_transcription_request_id" ], name: "idx_audio_transcription_batch_request"
    t.index [ "claimed_at" ], name: "idx_audio_transcription_batch_claimed_at"
    t.index [ "ai_audio_job_id", "position" ], name: "idx_audio_transcription_batch_position", unique: true
    t.index [ "state", "available_at" ], name: "idx_audio_transcription_batch_ready"
    t.check_constraint '"position" > 0 AND duration_ms > 0 AND duration_ms < 3600000 AND attempts >= 0 AND quota_wait_ms >= 0', name: "ai_audio_transcription_batch_bounds"
    t.check_constraint "dispatch_group > 0", name: "ai_audio_transcription_batch_dispatch_group"
    t.check_constraint "state::text = ANY (ARRAY['queued'::character varying, 'running'::character varying, 'quota_waiting'::character varying, 'completed'::character varying, 'failed'::character varying]::text[])", name: "ai_audio_transcription_batch_state"
  end

  create_table "ai_audio_transcription_requests", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "dispatch_id"
    t.string "gateway_request_id"
    t.string "model"
    t.bigint "batch_ids", null: false, array: true
    t.bigint "request_ms", null: false
    t.jsonb "parts", null: false
    t.string "outcome", null: false
    t.jsonb "response"
    t.jsonb "unplaced", default: [], null: false
    t.jsonb "unusable"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.jsonb "exchange"
    t.jsonb "raw_answer"
    t.jsonb "recovery"
    t.index [ "batch_ids" ], name: "idx_audio_transcription_request_batches", using: :gin
    t.index [ "created_at", "id" ], name: "idx_audio_transcription_request_time"
    t.index [ "gateway_request_id" ], name: "idx_audio_transcription_request_gateway"
    t.index [ "organization_id" ], name: "idx_audio_transcription_request_organization"
    t.check_constraint "outcome::text = 'answered'::text AND response IS NOT NULL OR outcome::text = 'unusable'::text AND unusable IS NOT NULL", name: "ai_audio_transcription_request_outcome"
  end

  create_table "ai_audit_events", force: :cascade do |t|
    t.bigint "organization_id"
    t.bigint "actor_user_id"
    t.bigint "audio_job_id"
    t.bigint "analysis_id"
    t.string "event", null: false
    t.string "operation", null: false
    t.jsonb "details", default: {}, null: false
    t.datetime "created_at", null: false
    t.virtual "gateway_request_id", type: :string, as: "COALESCE((details ->> 'gateway_request_id'::text), (details #>> '{provider_posts,0,gateway_request_id}'::text[]))", stored: true
    t.virtual "provider_calls", type: :jsonb, as: "\nCASE\n    WHEN (details ? 'provider_posts'::text) THEN (((((((\n    CASE\n        WHEN (jsonb_typeof(((details -> 'provider_posts'::text) -> 0)) = 'object'::text) THEN ('[]'::jsonb || ((((details -> 'provider_posts'::text) -> 0) - 'body'::text) - 'response'::text))\n        ELSE '[]'::jsonb\n    END ||\n    CASE\n        WHEN (jsonb_typeof(((details -> 'provider_posts'::text) -> 1)) = 'object'::text) THEN ('[]'::jsonb || ((((details -> 'provider_posts'::text) -> 1) - 'body'::text) - 'response'::text))\n        ELSE '[]'::jsonb\n    END) ||\n    CASE\n        WHEN (jsonb_typeof(((details -> 'provider_posts'::text) -> 2)) = 'object'::text) THEN ('[]'::jsonb || ((((details -> 'provider_posts'::text) -> 2) - 'body'::text) - 'response'::text))\n        ELSE '[]'::jsonb\n    END) ||\n    CASE\n        WHEN (jsonb_typeof(((details -> 'provider_posts'::text) -> 3)) = 'object'::text) THEN ('[]'::jsonb || ((((details -> 'provider_posts'::text) -> 3) - 'body'::text) - 'response'::text))\n        ELSE '[]'::jsonb\n    END) ||\n    CASE\n        WHEN (jsonb_typeof(((details -> 'provider_posts'::text) -> 4)) = 'object'::text) THEN ('[]'::jsonb || ((((details -> 'provider_posts'::text) -> 4) - 'body'::text) - 'response'::text))\n        ELSE '[]'::jsonb\n    END) ||\n    CASE\n        WHEN (jsonb_typeof(((details -> 'provider_posts'::text) -> 5)) = 'object'::text) THEN ('[]'::jsonb || ((((details -> 'provider_posts'::text) -> 5) - 'body'::text) - 'response'::text))\n        ELSE '[]'::jsonb\n    END) ||\n    CASE\n        WHEN (jsonb_typeof(((details -> 'provider_posts'::text) -> 6)) = 'object'::text) THEN ('[]'::jsonb || ((((details -> 'provider_posts'::text) -> 6) - 'body'::text) - 'response'::text))\n        ELSE '[]'::jsonb\n    END) ||\n    CASE\n        WHEN (jsonb_typeof(((details -> 'provider_posts'::text) -> 7)) = 'object'::text) THEN ('[]'::jsonb || ((((details -> 'provider_posts'::text) -> 7) - 'body'::text) - 'response'::text))\n        ELSE '[]'::jsonb\n    END)\n    ELSE NULL::jsonb\nEND", stored: true
    t.virtual "outline", type: :jsonb, as: "\nCASE\n    WHEN ((details ? 'provider_posts'::text) OR (details ? 'provider_response'::text)) THEN ((details - 'provider_posts'::text) - 'provider_response'::text)\n    ELSE NULL::jsonb\nEND", stored: true
    t.index [ "analysis_id" ], name: "index_ai_audit_events_on_analysis_id"
    t.index [ "audio_job_id", "id" ], name: "idx_ai_audit_job"
    t.index [ "created_at", "id" ], name: "index_ai_audit_events_on_created_at_and_id"
    t.index [ "created_at" ], name: "idx_ai_audit_computation_request", where: "(((event)::text = 'computation'::text) AND (details ? 'request'::text))"
    t.index [ "gateway_request_id" ], name: "idx_ai_audit_gateway_request", where: "(gateway_request_id IS NOT NULL)"
    t.index [ "id" ], name: "idx_ai_audit_retained_content", where: "((outline IS NOT NULL) AND (NOT (outline ? 'content_expired_at'::text)))"
    t.index [ "organization_id", "created_at", "id" ], name: "idx_ai_audit_org_time"
  end

  create_table "ai_system_settings", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.integer "lock_version", default: 0, null: false
    t.bigint "max_source_bytes", default: 157286400, null: false
    t.boolean "singleton", default: true, null: false
    t.datetime "updated_at", null: false
    t.integer "max_sources", default: 20, null: false
    t.integer "max_source_duration_ms", default: 21600000, null: false
    t.integer "max_segments", default: 1000, null: false
    t.boolean "compression_enabled", default: true, null: false
    t.integer "compression_threshold_db", default: 18, null: false
    t.decimal "audio_speed", precision: 3, scale: 2, default: "1.0", null: false
    t.integer "maximum_pause_ms", default: 1000, null: false
    t.index [ "singleton" ], name: "index_ai_system_settings_on_singleton", unique: true
    t.check_constraint "maximum_pause_ms >= 250 AND maximum_pause_ms <= 1000", name: "ai_system_settings_maximum_pause"
    t.check_constraint "max_source_bytes >= 1048576 AND max_source_bytes <= 524288000", name: "ai_system_settings_max_source_bytes"
    t.check_constraint "audio_speed >= 1.0 AND audio_speed <= 2.0", name: "ai_system_settings_audio_speed"
    t.check_constraint "compression_threshold_db >= 0 AND compression_threshold_db <= 80", name: "ai_system_settings_compression_threshold"
    t.check_constraint "max_segments >= 1 AND max_segments <= 1000", name: "ai_system_settings_max_segments"
    t.check_constraint "max_source_duration_ms >= 3600000 AND max_source_duration_ms <= 43200000", name: "ai_system_settings_max_source_duration"
    t.check_constraint "max_sources > 0", name: "ai_system_settings_max_sources"
    t.check_constraint "singleton", name: "ai_system_settings_singleton"
  end

  create_table "ai_usage_policies", force: :cascade do |t|
    t.string "name", null: false
    t.boolean "ai_enabled", null: false
    t.string "transcription_method", null: false
    t.boolean "cloud_correction", null: false
    t.boolean "usage_limits_enabled", default: false, null: false
    t.bigint "cloud_audio_daily_ms"
    t.bigint "cloud_audio_monthly_ms"
    t.integer "summary_daily_requests"
    t.integer "summary_monthly_requests"
    t.boolean "default_policy", default: false, null: false
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.jsonb "audio_split_settings", default: { "noise_db" => -35, "detection" => "silence", "padding_ms" => 150, "bitrate_kbps" => 96, "minimum_silence_ms" => 500 }, null: false
    t.boolean "proper_noun_correction", default: false, null: false
    t.boolean "drive_processing_enabled", default: true, null: false
    t.boolean "batch_processing_enabled", default: false, null: false
    t.integer "batch_daily_submission_limit"
    t.integer "batch_max_sources", default: 20, null: false
    t.integer "batch_request_max_audio_ms", default: 3599000, null: false
    t.integer "batch_request_max_recordings", default: 20, null: false
    t.integer "batch_preparation_timeout_ms", default: 3600000, null: false
    t.bigint "storage_limit_bytes"
    t.boolean "auto_tagging", default: false, null: false
    t.boolean "force_mp3_uploads", default: false, null: false
    t.index [ "default_policy" ], name: "index_ai_usage_policies_single_default", unique: true, where: "default_policy"
    t.index [ "name" ], name: "index_ai_usage_policies_on_name", unique: true
    t.check_constraint "batch_daily_submission_limit IS NULL OR batch_daily_submission_limit >= 0", name: "ai_usage_policies_batch_daily_submission_limit_non_negative"
    t.check_constraint "batch_max_sources > 0 AND batch_request_max_audio_ms > 0 AND batch_request_max_recordings > 0 AND batch_preparation_timeout_ms > 0", name: "ai_usage_policies_batch_settings_positive"
    t.check_constraint "cloud_audio_daily_ms IS NULL OR cloud_audio_daily_ms >= 0", name: "ai_usage_policies_cloud_audio_daily_ms_non_negative"
    t.check_constraint "cloud_audio_monthly_ms IS NULL OR cloud_audio_monthly_ms >= 0", name: "ai_usage_policies_cloud_audio_monthly_ms_non_negative"
    t.check_constraint "cloud_correction OR NOT proper_noun_correction", name: "ai_usage_policies_proper_nouns_need_correction"
    t.check_constraint "proper_noun_correction OR NOT auto_tagging", name: "ai_usage_policies_tagging_needs_proper_nouns"
    t.check_constraint "storage_limit_bytes IS NULL OR storage_limit_bytes >= 0", name: "ai_usage_policies_storage_limit_bytes_non_negative"
    t.check_constraint "summary_daily_requests IS NULL OR summary_daily_requests >= 0", name: "ai_usage_policies_summary_daily_requests_non_negative"
    t.check_constraint "summary_monthly_requests IS NULL OR summary_monthly_requests >= 0", name: "ai_usage_policies_summary_monthly_requests_non_negative"
    t.check_constraint "transcription_method::text <> 'none'::text OR NOT cloud_correction", name: "ai_usage_policies_correction_needs_transcription"
    t.check_constraint "transcription_method::text = ANY (ARRAY['browser'::character varying, 'whisper'::character varying, 'gemini'::character varying, 'none'::character varying]::text[])", name: "ai_usage_policies_transcription_method"
  end

  create_table "discord_accounts", force: :cascade do |t|
    t.bigint "user_id", null: false
    t.string "discord_user_id", null: false
    t.string "username", null: false
    t.string "display_name", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index [ "discord_user_id" ], name: "index_discord_accounts_on_discord_user_id", unique: true
    t.index [ "user_id" ], name: "index_discord_accounts_on_user_id", unique: true
  end

  create_table "discord_authentication_requests", force: :cascade do |t|
    t.string "token_digest", null: false
    t.string "state_digest", null: false
    t.text "code_verifier_ciphertext"
    t.bigint "organization_signup_link_id"
    t.bigint "user_id"
    t.datetime "expires_at", null: false
    t.datetime "used_at"
    t.datetime "created_at", null: false
    t.jsonb "referral_route"
    t.index [ "expires_at" ], name: "index_discord_authentication_requests_on_expires_at"
    t.index [ "organization_signup_link_id" ], name: "index_discord_authentication_requests_on_signup_link_id"
    t.index [ "token_digest" ], name: "index_discord_authentication_requests_on_token_digest", unique: true
    t.index [ "user_id" ], name: "index_discord_authentication_requests_on_user_id"
    t.check_constraint "(used_at IS NULL) = (code_verifier_ciphertext IS NOT NULL)", name: "discord_authentication_requests_verifier_until_used"
    t.check_constraint "organization_signup_link_id IS NULL OR user_id IS NULL", name: "discord_authentication_requests_single_purpose"
    t.check_constraint "referral_route IS NULL OR organization_signup_link_id IS NOT NULL", name: "discord_authentication_requests_referral_requires_signup_link"
  end

  create_table "drive_item_access_logs", force: :cascade do |t|
    t.string "action"
    t.string "actor_kind", default: "user", null: false
    t.boolean "actor_system_admin"
    t.string "batch_id"
    t.datetime "created_at", null: false
    t.bigint "drive_item_id"
    t.bigint "external_share_id"
    t.string "ip_address", null: false
    t.jsonb "metadata", default: {}, null: false
    t.datetime "occurred_at"
    t.bigint "organization_id", null: false
    t.string "request_id", null: false
    t.datetime "updated_at", null: false
    t.text "user_agent"
    t.bigint "user_id"
    t.index [ "actor_kind", "occurred_at" ], name: "index_drive_item_access_logs_on_actor_kind_and_occurred_at"
    t.index [ "batch_id" ], name: "index_drive_item_access_logs_on_batch_id"
    t.index [ "drive_item_id", "occurred_at" ], name: "index_access_logs_on_item_and_accessed_at"
    t.index [ "drive_item_id" ], name: "index_drive_item_access_logs_on_drive_item_id"
    t.index [ "external_share_id" ], name: "index_drive_item_access_logs_on_external_share_id"
    t.index [ "organization_id", "user_id", "drive_item_id", "action", "occurred_at" ], name: "index_drive_item_access_logs_on_stream_dedupe_lookup"
    t.index [ "organization_id" ], name: "index_drive_item_access_logs_on_organization_id"
    t.index [ "request_id", "action" ], name: "index_drive_item_access_logs_on_request_id_and_action"
    t.index [ "user_id", "occurred_at" ], name: "index_access_logs_on_user_and_accessed_at"
    t.index [ "user_id" ], name: "index_drive_item_access_logs_on_user_id"
    t.check_constraint "actor_kind::text = 'user'::text AND user_id IS NOT NULL AND external_share_id IS NULL OR actor_kind::text = 'external_share'::text AND user_id IS NULL OR actor_kind::text = 'anonymous'::text AND user_id IS NULL AND external_share_id IS NULL", name: "drive_item_access_logs_actor_consistency"
  end

  create_table "drive_item_tags", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "drive_item_id", null: false
    t.bigint "tag_id", null: false
    t.string "source", null: false
    t.bigint "created_by_user_id"
    t.datetime "removed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index [ "created_by_user_id" ], name: "index_drive_item_tags_on_created_by_user_id"
    t.index [ "drive_item_id", "tag_id" ], name: "idx_drive_item_tags_pair", unique: true
    t.index [ "tag_id", "drive_item_id" ], name: "idx_visible_drive_item_tags_by_tag", where: "(removed_at IS NULL)"
    t.check_constraint "source::text = ANY (ARRAY['manual'::character varying, 'automatic'::character varying]::text[])", name: "drive_item_tags_source"
  end

  create_table "drive_items", force: :cascade do |t|
    t.string "blob_path"
    t.string "content_type"
    t.datetime "created_at", null: false
    t.datetime "deleted_at"
    t.string "extension"
    t.string "file_hash"
    t.bigint "file_size"
    t.integer "item_type"
    t.string "name"
    t.bigint "organization_id", null: false
    t.bigint "owner_user_id", null: false
    t.bigint "parent_id"
    t.datetime "purged_at"
    t.bigint "purged_by_user_id"
    t.string "storage_key"
    t.string "trash_batch_id"
    t.bigint "trashed_by_ancestor_id"
    t.datetime "updated_at", null: false
    t.string "upload_ip_address"
    t.index [ "deleted_at" ], name: "index_drive_items_on_deleted_at"
    t.index [ "id", "organization_id" ], name: "idx_drive_items_tenant", unique: true
    t.index [ "organization_id", "file_hash" ], name: "index_non_purged_drive_items_on_org_and_hash", where: "(purged_at IS NULL)"
    t.index [ "organization_id", "file_size" ], name: "index_drive_items_on_storage_usage", where: "((purged_at IS NULL) AND (item_type = 0))"
    t.index [ "organization_id", "parent_id", "name", "extension" ], name: "index_active_drive_items_on_org_parent_name_extension", unique: true, where: "((deleted_at IS NULL) AND (purged_at IS NULL))"
    t.index [ "organization_id" ], name: "index_drive_items_on_organization_id"
    t.index [ "owner_user_id" ], name: "index_drive_items_on_owner_user_id"
    t.index [ "parent_id" ], name: "index_drive_items_on_parent_id"
    t.index [ "purged_at" ], name: "index_drive_items_on_purged_at"
    t.index [ "purged_by_user_id" ], name: "index_drive_items_on_purged_by_user_id"
    t.index [ "trash_batch_id" ], name: "index_drive_items_on_trash_batch_id"
    t.index [ "trashed_by_ancestor_id" ], name: "index_drive_items_on_trashed_by_ancestor_id"
  end

  create_table "drive_permissions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "drive_item_id", null: false
    t.integer "permission"
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index [ "drive_item_id" ], name: "index_drive_permissions_on_drive_item_id"
    t.index [ "user_id" ], name: "index_drive_permissions_on_user_id"
  end

  create_table "email_authentications", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.text "delivery_token_ciphertext"
    t.string "display_name"
    t.string "email"
    t.datetime "expires_at"
    t.bigint "organization_invite_id"
    t.bigint "organization_signup_link_id"
    t.string "purpose", default: "login", null: false
    t.string "token"
    t.datetime "updated_at", null: false
    t.datetime "used_at"
    t.bigint "user_id"
    t.index [ "organization_invite_id" ], name: "index_email_authentications_on_organization_invite_id"
    t.index [ "organization_signup_link_id" ], name: "index_email_authentications_on_organization_signup_link_id"
    t.index [ "purpose" ], name: "index_email_authentications_on_purpose"
    t.index [ "token" ], name: "index_email_authentications_on_token", unique: true
    t.index [ "user_id" ], name: "index_email_authentications_on_user_id"
    t.check_constraint "(purpose::text = 'discord_link'::text) = (user_id IS NOT NULL)", name: "email_authentications_discord_link_user"
    t.check_constraint "num_nonnulls(organization_invite_id, organization_signup_link_id) <= 1", name: "email_authentications_single_registration_source"
  end

  create_table "external_share_items", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "drive_item_id", null: false
    t.bigint "external_share_id", null: false
    t.datetime "updated_at", null: false
    t.index [ "drive_item_id" ], name: "index_external_share_items_on_drive_item_id"
    t.index [ "external_share_id", "drive_item_id" ], name: "idx_on_external_share_id_drive_item_id_9e200af3a2", unique: true
    t.index [ "external_share_id" ], name: "index_external_share_items_on_external_share_id"
  end

  create_table "external_shares", force: :cascade do |t|
    t.boolean "allow_bulk_download", default: false, null: false
    t.boolean "allow_download", default: true, null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_user_id", null: false
    t.datetime "expires_at"
    t.string "folder_share_mode", default: "snapshot", null: false
    t.string "name", null: false
    t.bigint "organization_id", null: false
    t.string "password_digest"
    t.datetime "revoked_at"
    t.string "token_digest", null: false
    t.datetime "updated_at", null: false
    t.index [ "created_by_user_id" ], name: "index_external_shares_on_created_by_user_id"
    t.index [ "organization_id", "created_by_user_id" ], name: "idx_on_organization_id_created_by_user_id_4049a50bf2"
    t.index [ "organization_id" ], name: "index_external_shares_on_organization_id"
    t.index [ "token_digest" ], name: "index_external_shares_on_token_digest", unique: true
    t.check_constraint "folder_share_mode::text = ANY (ARRAY['snapshot'::character varying::text, 'dynamic'::character varying::text])", name: "external_shares_folder_share_mode_check"
  end

  create_table "operation_logs", force: :cascade do |t|
    t.bigint "actor_external_share_id"
    t.string "actor_kind", default: "anonymous", null: false
    t.bigint "actor_user_id"
    t.jsonb "change_set", default: {}, null: false
    t.datetime "created_at", null: false
    t.string "ip_address"
    t.jsonb "metadata", default: {}, null: false
    t.datetime "occurred_at", null: false
    t.string "operation_type", null: false
    t.bigint "organization_id"
    t.string "request_id"
    t.string "result", default: "success", null: false
    t.bigint "target_id"
    t.string "target_type"
    t.datetime "updated_at", null: false
    t.text "user_agent"
    t.index [ "actor_external_share_id" ], name: "index_operation_logs_on_actor_external_share_id"
    t.index [ "actor_kind", "occurred_at" ], name: "index_operation_logs_on_actor_kind_and_occurred_at"
    t.index [ "actor_user_id", "occurred_at" ], name: "index_operation_logs_on_actor_user_id_and_occurred_at"
    t.index [ "actor_user_id" ], name: "index_operation_logs_on_actor_user_id"
    t.index [ "occurred_at" ], name: "index_operation_logs_on_occurred_at"
    t.index [ "operation_type" ], name: "index_operation_logs_on_operation_type"
    t.index [ "organization_id", "occurred_at" ], name: "index_operation_logs_on_organization_id_and_occurred_at"
    t.index [ "organization_id" ], name: "index_operation_logs_on_organization_id"
    t.index [ "target_type", "target_id" ], name: "index_operation_logs_on_target_type_and_target_id"
    t.check_constraint "actor_kind::text = 'user'::text AND actor_user_id IS NOT NULL AND actor_external_share_id IS NULL OR actor_kind::text = 'external_share'::text AND actor_user_id IS NULL AND actor_external_share_id IS NOT NULL OR actor_kind::text = 'anonymous'::text AND actor_user_id IS NULL AND actor_external_share_id IS NULL", name: "operation_logs_actor_consistency"
  end

  create_table "organization_invites", force: :cascade do |t|
    t.string "code", null: false
    t.datetime "created_at", null: false
    t.string "email"
    t.datetime "expires_at", null: false
    t.bigint "invited_by_user_id"
    t.bigint "organization_id"
    t.bigint "organization_reservation_id"
    t.datetime "revoked_at"
    t.integer "role", default: 0, null: false
    t.datetime "stand_by_at"
    t.bigint "stand_by_user_id"
    t.datetime "updated_at", null: false
    t.datetime "used_at"
    t.bigint "used_by_user_id"
    t.index "lower((email)::text)", name: "index_organization_invites_on_lower_email"
    t.index [ "code" ], name: "index_organization_invites_on_code", unique: true
    t.index [ "invited_by_user_id" ], name: "index_organization_invites_on_invited_by_user_id"
    t.index [ "organization_id" ], name: "index_organization_invites_on_organization_id"
    t.index [ "organization_reservation_id" ], name: "index_active_organization_invites_on_reservation", unique: true, where: "((used_at IS NULL) AND (revoked_at IS NULL))"
    t.index [ "organization_reservation_id" ], name: "index_organization_invites_on_reservation"
    t.index [ "revoked_at" ], name: "index_organization_invites_on_revoked_at"
    t.index [ "stand_by_user_id" ], name: "index_organization_invites_on_stand_by_user_id"
    t.index [ "used_by_user_id" ], name: "index_organization_invites_on_used_by_user_id"
    t.check_constraint "num_nonnulls(organization_id, organization_reservation_id) = 1", name: "organization_invites_single_destination"
  end

  create_table "organization_memberships", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "joined_at"
    t.bigint "organization_id", null: false
    t.integer "role", default: 0, null: false
    t.integer "status", default: 1, null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index [ "organization_id", "user_id" ], name: "index_organization_memberships_on_organization_id_and_user_id", unique: true
    t.index [ "organization_id" ], name: "index_organization_memberships_on_organization_id"
    t.index [ "user_id" ], name: "index_organization_memberships_on_user_id"
  end

  create_table "organization_reservations", force: :cascade do |t|
    t.string "admin_name", null: false
    t.string "organization_name"
    t.boolean "audio_only_uploads", default: false, null: false
    t.bigint "ai_usage_policy_id", null: false
    t.bigint "created_by_user_id", null: false
    t.bigint "organization_id"
    t.datetime "completed_at"
    t.datetime "cancelled_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "organization_signup_link_id"
    t.bigint "registrant_user_id"
    t.jsonb "referral_route"
    t.index [ "ai_usage_policy_id" ], name: "index_organization_reservations_on_ai_usage_policy_id"
    t.index [ "created_by_user_id" ], name: "index_organization_reservations_on_created_by_user_id"
    t.index [ "organization_id" ], name: "index_organization_reservations_on_organization_id", unique: true
    t.index [ "organization_signup_link_id" ], name: "index_organization_reservations_on_organization_signup_link_id"
    t.index [ "registrant_user_id" ], name: "index_organization_reservations_on_registrant_user_id", unique: true
    t.check_constraint "(organization_id IS NULL) = (completed_at IS NULL)", name: "organization_reservations_completion"
    t.check_constraint "(organization_signup_link_id IS NULL) = (registrant_user_id IS NULL)", name: "organization_reservations_signup_registrant"
    t.check_constraint "completed_at IS NULL OR cancelled_at IS NULL", name: "organization_reservations_single_outcome"
    t.check_constraint "referral_route IS NULL OR organization_signup_link_id IS NOT NULL", name: "organization_reservations_referral_requires_signup_link"
  end

  create_table "organization_signup_links", force: :cascade do |t|
    t.string "code", null: false
    t.string "admin_name", null: false
    t.bigint "ai_usage_policy_id", null: false
    t.boolean "audio_only_uploads", default: false, null: false
    t.integer "remaining_uses"
    t.integer "used_count", default: 0, null: false
    t.datetime "expires_at"
    t.datetime "revoked_at"
    t.bigint "created_by_user_id", null: false
    t.integer "lock_version", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "registration_method", default: "any", null: false
    t.index [ "ai_usage_policy_id" ], name: "index_organization_signup_links_on_ai_usage_policy_id"
    t.index [ "code" ], name: "index_organization_signup_links_on_code", unique: true
    t.index [ "created_by_user_id" ], name: "index_organization_signup_links_on_created_by_user_id"
    t.check_constraint "registration_method IN ('any', 'email', 'discord')", name: "organization_signup_links_registration_method"
    t.check_constraint "remaining_uses IS NULL OR remaining_uses >= 0", name: "organization_signup_links_remaining_uses_non_negative"
    t.check_constraint "used_count >= 0", name: "organization_signup_links_used_count_non_negative"
  end

  create_table "organizations", force: :cascade do |t|
    t.boolean "audio_only_uploads", default: false, null: false
    t.datetime "created_at", null: false
    t.text "description"
    t.string "name"
    t.datetime "updated_at", null: false
    t.bigint "ai_usage_policy_id", null: false
    t.string "naming_examples", default: [], null: false, array: true
    t.index [ "ai_usage_policy_id" ], name: "index_organizations_on_ai_usage_policy_id"
  end

  create_table "push_deliveries", force: :cascade do |t|
    t.bigint "ai_audio_submission_id", null: false
    t.integer "attempts", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "next_attempt_at", null: false
    t.bigint "push_subscription_id", null: false
    t.string "state", default: "pending", null: false
    t.datetime "updated_at", null: false
    t.index [ "ai_audio_submission_id", "push_subscription_id" ], name: "idx_push_delivery_once", unique: true
    t.index [ "next_attempt_at" ], name: "idx_push_delivery_due", where: "((state)::text = 'pending'::text)"
    t.index [ "push_subscription_id" ], name: "index_push_deliveries_on_push_subscription_id"
    t.check_constraint "state::text = ANY (ARRAY['pending'::character varying, 'delivered'::character varying, 'failed'::character varying]::text[])", name: "push_deliveries_state"
  end

  create_table "push_subscriptions", force: :cascade do |t|
    t.string "auth", null: false
    t.datetime "created_at", null: false
    t.text "endpoint", null: false
    t.string "p256dh", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index [ "endpoint" ], name: "index_push_subscriptions_on_endpoint", unique: true
    t.index [ "user_id" ], name: "index_push_subscriptions_on_user_id"
  end

  create_table "system_events", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "error_class"
    t.text "error_message"
    t.string "event_type", null: false
    t.string "job_id"
    t.jsonb "metadata", default: {}, null: false
    t.datetime "occurred_at", null: false
    t.bigint "organization_id"
    t.bigint "related_user_id"
    t.string "request_id"
    t.string "severity", null: false
    t.string "source", null: false
    t.bigint "target_id"
    t.string "target_type"
    t.string "trace_id"
    t.datetime "updated_at", null: false
    t.index [ "event_type", "occurred_at" ], name: "index_system_events_on_event_type_and_occurred_at"
    t.index [ "job_id" ], name: "index_system_events_on_job_id"
    t.index [ "organization_id", "occurred_at" ], name: "index_system_events_on_organization_id_and_occurred_at"
    t.index [ "organization_id" ], name: "index_system_events_on_organization_id"
    t.index [ "related_user_id" ], name: "index_system_events_on_related_user_id"
    t.index [ "request_id" ], name: "index_system_events_on_request_id"
    t.index [ "severity", "occurred_at" ], name: "index_system_events_on_severity_and_occurred_at"
    t.index [ "source", "occurred_at" ], name: "index_system_events_on_source_and_occurred_at"
    t.index [ "target_type", "target_id" ], name: "index_system_events_on_target_type_and_target_id"
    t.index [ "trace_id" ], name: "index_system_events_on_trace_id"
  end

  create_table "tags", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "name", null: false
    t.string "normalized_name", null: false
    t.string "origin_name"
    t.datetime "deleted_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index [ "id", "organization_id" ], name: "idx_tags_tenant", unique: true
    t.index [ "organization_id", "normalized_name" ], name: "idx_active_tags_name", unique: true, where: "(deleted_at IS NULL)"
    t.index [ "organization_id", "origin_name" ], name: "idx_tags_origin_name", unique: true
  end

  create_table "upload_attempts", force: :cascade do |t|
    t.string "block_reason"
    t.string "client_upload_id", null: false
    t.datetime "created_at", null: false
    t.bigint "drive_item_id"
    t.string "error_code"
    t.string "file_hash"
    t.datetime "last_transition_at"
    t.jsonb "metadata", default: {}, null: false
    t.bigint "organization_id", null: false
    t.bigint "retry_count", default: 0, null: false
    t.string "staging_path"
    t.string "state", null: false
    t.string "storage_key"
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index [ "drive_item_id" ], name: "index_upload_attempts_on_drive_item_id"
    t.index [ "file_hash" ], name: "index_upload_attempts_on_file_hash"
    t.index [ "organization_id", "client_upload_id" ], name: "index_upload_attempts_on_org_and_client_upload_id", unique: true
    t.index [ "organization_id" ], name: "index_upload_attempts_on_organization_id"
    t.index [ "state", "updated_at" ], name: "index_upload_attempts_on_state_and_updated_at"
    t.index [ "user_id" ], name: "index_upload_attempts_on_user_id"
  end

  create_table "upload_metrics", force: :cascade do |t|
    t.bigint "average_file_size_bytes", default: 0, null: false
    t.string "backend_version"
    t.bigint "background_duration_ms", default: 0, null: false
    t.bigint "between_100mb_and_1gb_count", default: 0, null: false
    t.bigint "between_1mb_and_100mb_count", default: 0, null: false
    t.bigint "cancelled_files", default: 0, null: false
    t.datetime "completed_at"
    t.bigint "completed_bytes", default: 0, null: false
    t.bigint "completed_files", default: 0, null: false
    t.datetime "created_at", null: false
    t.bigint "effective_throughput_bytes_per_second", default: 0, null: false
    t.bigint "elapsed_ms", default: 0, null: false
    t.bigint "encoding_ms"
    t.jsonb "error_code_counts", default: {}, null: false
    t.bigint "failed_files", default: 0, null: false
    t.string "frontend_version"
    t.jsonb "http_status_counts", default: {}, null: false
    t.datetime "last_observed_at", null: false
    t.bigint "long_task_count", default: 0, null: false
    t.bigint "long_task_max_duration_ms", default: 0, null: false
    t.bigint "long_task_total_duration_ms", default: 0, null: false
    t.integer "max_concurrency", default: 1, null: false
    t.bigint "max_file_size_bytes", default: 0, null: false
    t.integer "max_relative_depth", default: 0, null: false
    t.jsonb "metadata", default: {}, null: false
    t.bigint "min_file_size_bytes", default: 0, null: false
    t.bigint "organization_id", null: false
    t.bigint "over_1gb_count", default: 0, null: false
    t.bigint "progress_stall_count", default: 0, null: false
    t.jsonb "request_ids", default: [], null: false
    t.bigint "retried_files", default: 0, null: false
    t.bigint "retry_count", default: 0, null: false
    t.datetime "started_at", null: false
    t.string "status", default: "in_progress", null: false
    t.bigint "total_bytes", default: 0, null: false
    t.bigint "total_files", default: 0, null: false
    t.bigint "transfer_ms"
    t.bigint "under_1mb_count", default: 0, null: false
    t.datetime "updated_at", null: false
    t.string "upload_kind", default: "single", null: false
    t.uuid "upload_session_id", null: false
    t.bigint "user_id", null: false
    t.index [ "organization_id", "started_at" ], name: "index_upload_metrics_on_organization_id_and_started_at"
    t.index [ "organization_id" ], name: "index_upload_metrics_on_organization_id"
    t.index [ "started_at" ], name: "index_upload_metrics_on_started_at"
    t.index [ "status", "last_observed_at" ], name: "index_upload_metrics_on_status_and_last_observed_at"
    t.index [ "status", "started_at" ], name: "index_upload_metrics_on_status_and_started_at"
    t.index [ "upload_session_id" ], name: "index_upload_metrics_on_upload_session_id", unique: true
    t.index [ "user_id", "started_at" ], name: "index_upload_metrics_on_user_id_and_started_at"
    t.index [ "user_id" ], name: "index_upload_metrics_on_user_id"
  end

  create_table "user_email_changes", force: :cascade do |t|
    t.datetime "cancelled_at"
    t.datetime "created_at", null: false
    t.datetime "expires_at", null: false
    t.string "new_email", null: false
    t.string "token_digest", null: false
    t.datetime "updated_at", null: false
    t.datetime "used_at"
    t.bigint "user_id", null: false
    t.index "lower((new_email)::text)", name: "index_active_email_changes_on_lower_new_email", unique: true, where: "((used_at IS NULL) AND (cancelled_at IS NULL))"
    t.index [ "token_digest" ], name: "index_user_email_changes_on_token_digest", unique: true
    t.index [ "user_id" ], name: "index_active_email_changes_on_user_id", unique: true, where: "((used_at IS NULL) AND (cancelled_at IS NULL))"
    t.index [ "user_id" ], name: "index_user_email_changes_on_user_id"
  end

  create_table "users", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "display_name"
    t.string "email"
    t.string "encrypted_password", default: "", null: false
    t.datetime "last_sign_in_at"
    t.string "name"
    t.bigint "organization_id"
    t.datetime "remember_created_at"
    t.datetime "reset_password_sent_at"
    t.string "reset_password_token"
    t.integer "role", default: 0, null: false
    t.datetime "suspended_at"
    t.datetime "updated_at", null: false
    t.index "lower((email)::text)", name: "index_users_on_lower_email_unique", unique: true
    t.index [ "last_sign_in_at" ], name: "index_users_on_last_sign_in_at"
    t.index [ "organization_id", "display_name" ], name: "index_users_on_org_id_and_display_name", unique: true, where: "(display_name IS NOT NULL)"
    t.index [ "organization_id" ], name: "index_users_on_organization_id"
    t.index [ "reset_password_token" ], name: "index_users_on_reset_password_token", unique: true
    t.index [ "role" ], name: "index_users_on_role"
    t.index [ "suspended_at" ], name: "index_users_on_suspended_at"
  end

  add_foreign_key "ai_audio_analyses", "ai_audio_segments"
  add_foreign_key "ai_audio_analysis_usages", "ai_audio_analyses"
  add_foreign_key "ai_audio_analysis_usages", "organization_memberships"
  add_foreign_key "ai_audio_analysis_usages", "organizations"
  add_foreign_key "ai_audio_export_requests", "ai_audio_jobs", on_delete: :cascade
  add_foreign_key "ai_audio_export_requests", "users", on_delete: :cascade
  add_foreign_key "ai_audio_jobs", "ai_audio_submissions", column: [ "ai_audio_submission_id", "organization_id" ], primary_key: [ "id", "organization_id" ]
  add_foreign_key "ai_audio_jobs", "drive_items", column: "destination_id"
  add_foreign_key "ai_audio_jobs", "drive_items", column: "output_folder_id"
  add_foreign_key "ai_audio_jobs", "drive_items", column: "source_id"
  add_foreign_key "ai_audio_jobs", "organization_memberships"
  add_foreign_key "ai_audio_jobs", "organizations"
  add_foreign_key "ai_audio_segments", "ai_audio_jobs"
  add_foreign_key "ai_audio_segments", "drive_items"
  add_foreign_key "ai_audio_submissions", "organization_memberships"
  add_foreign_key "ai_audio_submissions", "organizations"
  add_foreign_key "ai_audio_transcript_edits", "ai_audio_jobs", on_delete: :cascade
  add_foreign_key "ai_audio_transcript_revisions", "ai_audio_transcript_edits", on_delete: :cascade
  add_foreign_key "ai_audio_transcript_revisions", "users", on_delete: :nullify
  add_foreign_key "ai_audio_transcript_sentences", "ai_audio_jobs", on_delete: :cascade
  add_foreign_key "ai_audio_transcript_words", "ai_audio_analyses", on_delete: :cascade
  add_foreign_key "ai_audio_transcript_words", "ai_audio_jobs", on_delete: :cascade
  add_foreign_key "ai_audio_transcript_words", "ai_audio_segments", on_delete: :nullify
  add_foreign_key "ai_audio_transcript_words", "ai_audio_transcription_batches", on_delete: :cascade
  add_foreign_key "ai_audio_transcription_batches", "ai_audio_jobs"
  add_foreign_key "ai_audio_transcription_batches", "ai_audio_transcription_requests", on_delete: :nullify
  add_foreign_key "ai_audio_transcription_requests", "organizations", on_delete: :cascade
  add_foreign_key "ai_audit_events", "organizations"
  add_foreign_key "ai_audit_events", "users", column: "actor_user_id", on_delete: :nullify
  add_foreign_key "discord_accounts", "users"
  add_foreign_key "discord_authentication_requests", "organization_signup_links", on_delete: :cascade
  add_foreign_key "discord_authentication_requests", "users", on_delete: :cascade
  add_foreign_key "drive_item_access_logs", "drive_items", on_delete: :nullify
  add_foreign_key "drive_item_access_logs", "external_shares", on_delete: :nullify
  add_foreign_key "drive_item_access_logs", "organizations"
  add_foreign_key "drive_item_access_logs", "users"
  add_foreign_key "drive_item_tags", "drive_items", column: [ "drive_item_id", "organization_id" ], primary_key: [ "id", "organization_id" ]
  add_foreign_key "drive_item_tags", "organizations"
  add_foreign_key "drive_item_tags", "tags", column: [ "tag_id", "organization_id" ], primary_key: [ "id", "organization_id" ]
  add_foreign_key "drive_item_tags", "users", column: "created_by_user_id", on_delete: :nullify
  add_foreign_key "drive_items", "drive_items", column: "parent_id"
  add_foreign_key "drive_items", "organizations"
  add_foreign_key "drive_items", "users", column: "owner_user_id"
  add_foreign_key "drive_items", "users", column: "purged_by_user_id"
  add_foreign_key "drive_permissions", "drive_items"
  add_foreign_key "drive_permissions", "users"
  add_foreign_key "email_authentications", "organization_invites"
  add_foreign_key "email_authentications", "organization_signup_links"
  add_foreign_key "email_authentications", "users", on_delete: :cascade
  add_foreign_key "external_share_items", "drive_items"
  add_foreign_key "external_share_items", "external_shares"
  add_foreign_key "external_shares", "organizations"
  add_foreign_key "external_shares", "users", column: "created_by_user_id"
  add_foreign_key "operation_logs", "external_shares", column: "actor_external_share_id", on_delete: :nullify
  add_foreign_key "operation_logs", "organizations"
  add_foreign_key "operation_logs", "users", column: "actor_user_id"
  add_foreign_key "organization_invites", "organization_reservations"
  add_foreign_key "organization_invites", "organizations"
  add_foreign_key "organization_invites", "users", column: "invited_by_user_id"
  add_foreign_key "organization_invites", "users", column: "stand_by_user_id"
  add_foreign_key "organization_invites", "users", column: "used_by_user_id"
  add_foreign_key "organization_memberships", "organizations"
  add_foreign_key "organization_memberships", "users"
  add_foreign_key "organization_reservations", "ai_usage_policies", on_delete: :restrict
  add_foreign_key "organization_reservations", "organizations"
  add_foreign_key "organization_reservations", "users", column: "created_by_user_id"
  add_foreign_key "organization_reservations", "organization_signup_links"
  add_foreign_key "organization_reservations", "users", column: "registrant_user_id"
  add_foreign_key "organization_signup_links", "ai_usage_policies", on_delete: :restrict
  add_foreign_key "organization_signup_links", "users", column: "created_by_user_id"
  add_foreign_key "organizations", "ai_usage_policies", on_delete: :restrict
  add_foreign_key "push_deliveries", "ai_audio_submissions", on_delete: :cascade
  add_foreign_key "push_deliveries", "push_subscriptions", on_delete: :cascade
  add_foreign_key "push_subscriptions", "users"
  add_foreign_key "system_events", "organizations"
  add_foreign_key "system_events", "users", column: "related_user_id"
  add_foreign_key "tags", "organizations"
  add_foreign_key "upload_attempts", "drive_items"
  add_foreign_key "upload_attempts", "organizations"
  add_foreign_key "upload_attempts", "users"
  add_foreign_key "upload_metrics", "organizations"
  add_foreign_key "upload_metrics", "users"
  add_foreign_key "user_email_changes", "users"
  add_foreign_key "users", "organizations"
end
