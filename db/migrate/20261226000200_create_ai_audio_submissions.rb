class CreateAiAudioSubmissions < ActiveRecord::Migration[8.1]
  # 利用者が開始した1回の操作（既存の submission_id）を、ジョブの親の行として持つ。
  # 方式と、一括処理の開始時点のポリシーの値を残し、処理中にポリシーが変わっても始めた処理の意味を変えない。
  #
  # ai_audio_jobs.submission_id は残す（Go と監視画面が読む）。ai_audio_submission_id は、入れ替え中の
  # 古い Rails がジョブを作れるように NULL を許し、NULL はドライブ統合型として扱う。
  def up
    create_table :ai_audio_submissions do |t|
      t.references :organization, null: false, foreign_key: true, index: false
      t.references :organization_membership, null: false, foreign_key: true, index: false
      t.uuid :submission_id, null: false
      t.string :processing_mode, null: false
      t.datetime :started_at, null: false
      t.integer :request_max_audio_ms
      t.integer :request_max_recordings
      t.integer :preparation_timeout_ms
      t.timestamps
      t.index %i[organization_membership_id submission_id], unique: true, name: "idx_ai_audio_submission_request"
      t.index %i[organization_id processing_mode started_at], name: "idx_ai_audio_submission_daily_count"
      # ジョブの複合外部キーの参照先。別の組織の submission にジョブを結びつけられないようにする。
      t.index %i[id organization_id], unique: true, name: "idx_ai_audio_submission_tenant"
      t.check_constraint "processing_mode IN ('drive', 'batch')", name: "ai_audio_submissions_processing_mode"
      t.check_constraint "processing_mode <> 'batch' OR num_nonnulls(request_max_audio_ms, request_max_recordings, preparation_timeout_ms) = 3",
        name: "ai_audio_submissions_batch_settings"
    end
    add_column :ai_audio_jobs, :ai_audio_submission_id, :bigint

    # 既存のジョブは、すべてドライブ統合型で始めたもの。
    execute <<~SQL
      INSERT INTO ai_audio_submissions (organization_id, organization_membership_id, submission_id, processing_mode, started_at, created_at, updated_at)
      SELECT organization_id, organization_membership_id, submission_id, 'drive', min(created_at), min(created_at), min(created_at)
      FROM ai_audio_jobs GROUP BY organization_id, organization_membership_id, submission_id
    SQL
    execute <<~SQL
      UPDATE ai_audio_jobs AS job SET ai_audio_submission_id = submission.id
      FROM ai_audio_submissions AS submission
      WHERE submission.organization_membership_id = job.organization_membership_id AND submission.submission_id = job.submission_id
    SQL

    add_index :ai_audio_jobs, :ai_audio_submission_id
    add_foreign_key :ai_audio_jobs, :ai_audio_submissions, column: %i[ai_audio_submission_id organization_id], primary_key: %i[id organization_id]
  end

  def down
    remove_foreign_key :ai_audio_jobs, :ai_audio_submissions
    remove_column :ai_audio_jobs, :ai_audio_submission_id
    drop_table :ai_audio_submissions
  end
end
