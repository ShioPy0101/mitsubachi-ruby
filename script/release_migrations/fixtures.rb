# frozen_string_literal: true

require "digest"

module ReleaseMigrationFixtures
  TIME = "2026-01-01T00:00:00Z"
  SHARE_TOKEN = "local-migration-verification-share"
  FILES = {
    "main-verification-source.txt" => "existing source bytes\n",
    "main-verification-segment.txt" => "existing processed segment bytes\n"
  }.freeze

  def self.insert(db, table, **attributes)
    columns = db.exec_params("SELECT column_name FROM information_schema.columns WHERE table_schema = 'public' AND table_name = $1", [ table ]).column_values(0)
    %w[created_at updated_at].each { |name| attributes[name] = TIME if columns.include?(name) }
    names, values = attributes.to_a.transpose
    markers = values.each_index.map { |index| "$#{index + 1}" }.join(", ")
    db.exec_params("INSERT INTO #{db.quote_ident(table)} (#{names.map { |name| db.quote_ident(name.to_s) }.join(', ')}) VALUES (#{markers})", values)
  end

  def self.seed_main(db)
    insert(db, "organizations", id: 1, name: "Verification Alpha")
    insert(db, "organizations", id: 2, name: "Verification Beta")
    # 同一ユーザーの旧ロール・主所属と所属ロールが異なる行を意図的に保持する。
    [
      [ 1, "member", 1, 0, nil ], [ 2, "mixed", 1, 1, nil ],
      [ 3, "system", 2, 2, nil ], [ 4, "unaffiliated", nil, 2, nil ],
      [ 5, "account-suspended", 1, 0, TIME ], [ 6, "membership-suspended", 1, 0, nil ]
    ].each do |id, name, organization, role, suspended_at|
      insert(db, "users", id:, email: "#{name}@migration.example.test", name: name,
        organization_id: organization, role:, suspended_at:)
    end
    [
      [ 1, 1, 1, 0, 1 ], [ 2, 2, 1, 0, 1 ], [ 3, 2, 2, 1, 1 ],
      [ 4, 3, 2, 0, 1 ], [ 5, 5, 1, 0, 1 ], [ 6, 6, 1, 1, 2 ]
    ].each do |id, user_id, organization_id, role, status|
      insert(db, "organization_memberships", id:, user_id:, organization_id:, role:, status:, joined_at: TIME)
    end
    insert(db, "drive_items", id: 1, organization_id: 1, owner_user_id: 1, name: "Existing folder", item_type: 1)
    FILES.each_with_index do |(key, contents), index|
      insert(db, "drive_items", id: index + 2, parent_id: 1, organization_id: 1, owner_user_id: 1,
        name: File.basename(key, ".txt"), extension: "txt", item_type: 0, file_size: contents.bytesize,
        file_hash: Digest::SHA256.hexdigest(contents), content_type: "text/plain", storage_key: key, blob_path: key)
    end
    insert(db, "drive_items", id: 4, organization_id: 2, owner_user_id: 2, name: "Other tenant folder", item_type: 1)
    insert(db, "drive_permissions", id: 1, drive_item_id: 2, user_id: 1, permission: 0)
    insert(db, "external_shares", id: 1, organization_id: 1, created_by_user_id: 1, name: "Existing share",
      token_digest: Digest::SHA256.hexdigest(SHARE_TOKEN))
    insert(db, "external_share_items", id: 1, drive_item_id: 2, external_share_id: 1)
    insert(db, "operation_logs", id: 1, organization_id: 1, actor_kind: "user", actor_user_id: 1,
      target_type: "DriveItem", target_id: 2, operation_type: "drive_item.created", occurred_at: TIME)
    insert(db, "drive_item_access_logs", id: 1, organization_id: 1, actor_kind: "user", user_id: 1,
      drive_item_id: 2, action: "download", occurred_at: TIME, request_id: "verification-fixture", ip_address: "127.0.0.1")
    %w[organizations users organization_memberships drive_items operation_logs drive_item_access_logs].each do |table|
      db.exec("SELECT setval(pg_get_serial_sequence('#{table}', 'id'), (SELECT MAX(id) FROM #{table}))")
    end
  end

  def self.seed_split(db)
    insert(db, "ai_material_tenant_settings", id: 1, organization_id: 1)
    insert(db, "ai_material_membership_settings", id: 1, organization_membership_id: 1, enabled: true, can_upload: true, can_split: true)
    insert(db, "ai_audio_jobs", id: 1, organization_id: 1, organization_membership_id: 1,
      source_id: 2, output_folder_id: 1, submission_id: "913a01cb-a60f-4dd7-aa29-acf97685dc6a", state: "completed")
    insert(db, "ai_audio_segments", id: 1, ai_audio_job_id: 1, drive_item_id: 3, position: 1, start_ms: 0, end_ms: 1000)
    insert(db, "ai_audit_events", id: 1, organization_id: 1, actor_user_id: 1,
      audio_job_id: 1, event: "completed", operation: "split")
  end

  def self.seed_analysis(db)
    db.exec(<<~SQL)
      UPDATE ai_material_tenant_settings
      SET cloud_audio_daily_ms = 120000, processing_options = '{"enabled": true, "transcription": "browser"}'
      WHERE id = 1
    SQL
    db.exec("UPDATE ai_material_membership_settings SET can_analyze = true WHERE id = 1")
    insert(db, "ai_audio_analyses", id: 1, ai_audio_segment_id: 1,
      source_sha256: Digest::SHA256.hexdigest(FILES.fetch("main-verification-segment.txt")),
      transcription_state: "succeeded", transcription_method: "browser", transcription: "Existing transcription",
      summary_state: "succeeded", summary: '{"overview": "Existing summary"}')
    insert(db, "ai_audio_analysis_usages", id: 1, ai_audio_analysis_id: 1,
      organization_id: 1, organization_membership_id: 1, operation: "transcription", model: "fixture",
      state: "consumed", audio_ms: 1000, request_count: 1, estimated_cost_micro_usd: 0)
    insert(db, "ai_audit_events", id: 2, organization_id: 1, actor_user_id: 1,
      audio_job_id: 1, analysis_id: 1, event: "completed", operation: "transcription")
  end
end
