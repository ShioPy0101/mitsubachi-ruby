require "test_helper"

class AiQuotaWaitCancelTest < ActionDispatch::IntegrationTest
  setup do
    @actor = users(:one)
    @organization = organizations(:one)
    @membership = @actor.active_membership_for(@organization)
    configure_ai!(@organization, { "enabled" => true, "gemini" => true, "transcription" => "cloud" })
    sign_in_with_magic_link(@actor)
    # Go の migration（0001 の表、0004 の再試行、0006 の取り消し）と同じ契約。
    connection.execute(<<~SQL)
      CREATE TABLE IF NOT EXISTS ai_audio_collection_reviews (audio_job_id bigint PRIMARY KEY, state text NOT NULL DEFAULT 'waiting',
        lease_token text, lease_expires_at timestamptz, input jsonb, result jsonb, error_code text,
        created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now(),
        next_attempt_at timestamptz, retry_count integer NOT NULL DEFAULT 0, stage_progress jsonb);
      CREATE OR REPLACE FUNCTION retry_ai_audio_collection_review(job_id bigint) RETURNS boolean LANGUAGE sql AS $$
        WITH changed AS (UPDATE ai_audio_collection_reviews SET state = 'waiting', error_code = NULL, next_attempt_at = NULL,
          retry_count = 0, updated_at = now() WHERE audio_job_id = job_id AND state = 'failed' RETURNING 1)
        SELECT EXISTS (SELECT 1 FROM changed);
      $$;
      CREATE OR REPLACE FUNCTION cancel_ai_audio_collection_quota_wait(job_id bigint) RETURNS boolean LANGUAGE sql AS $$
        WITH changed AS (UPDATE ai_audio_collection_reviews AS review
             SET state = 'failed', error_code = 'review_cancelled', next_attempt_at = NULL, updated_at = now()
           WHERE review.audio_job_id = job_id AND review.state = 'waiting'
             AND (review.error_code = 'quota_waiting' OR EXISTS (
               SELECT 1 FROM ai_audio_segments AS segment
               JOIN ai_audio_analyses AS analysis ON analysis.ai_audio_segment_id = segment.id
               WHERE segment.ai_audio_job_id = job_id AND analysis.error_code = 'quota_wait_cancelled'))
          RETURNING 1)
        SELECT EXISTS (SELECT 1 FROM changed);
      $$;
    SQL
  end

  test "アップロードした本人は、文字起こしと要約の利用枠待ちを取り消せ、後から再試行できる" do
    job = create_job!
    segment = job.ai_audio_segments.sole
    other = create_segment!(job, 2)
    recovers = 9.hours.from_now
    batch = job.ai_audio_transcription_batches.create!(position: 1, duration_ms: 1000, state: "quota_waiting",
      parts: [ { "start_ms" => 0, "end_ms" => 1000, "source_start_ms" => 0, "source_end_ms" => 1000 } ], segment_ids: [ segment.id ],
      available_at: recovers, quota_wait_started_at: Time.current)
    waiting = segment.ai_audio_analysis
    waiting.update!(transcription_state: "queued", transcription: nil)
    usage = waiting.ai_audio_analysis_usages.create!(operation: "transcription", state: "reserved", model: "gemini-transcribe-1", request_count: 1, estimated_cost_micro_usd: 0, audio_ms: 1000,
      organization: @organization, organization_membership: @membership)
    naming = other.ai_audio_analysis
    naming.update!(summary_state: "queued", error_code: "quota_waiting", available_at: recovers)

    connection.execute("INSERT INTO ai_audio_collection_reviews (audio_job_id) VALUES (#{job.id})")

    post cancel_path(job)
    assert_response :accepted
    assert_equal true, response.parsed_body.dig("data", "quota_wait_cancelled")
    # 前段を待っていた全体補正も、失敗ではなく取り消しで止まる。
    assert_equal [ "failed", "review_cancelled" ], review_state(job)
    assert_equal [ "failed", true ], [ batch.reload.state, batch.retryable ]
    assert_equal [ "failed", "quota_wait_cancelled" ], [ waiting.reload.transcription_state, waiting.error_code ]
    assert_equal "released", usage.reload.state
    assert_equal [ "failed", "quota_wait_cancelled", nil ], [ naming.reload.summary_state, naming.error_code, naming.available_at ]
    event = AiAuditEvent.find_by!(audio_job_id: job.id, event: "quota_wait_cancelled")
    assert_equal [ %w[transcription naming review], "uploader", @actor.id ],
      [ event.details["stages"], event.details["cancelled_by"], event.actor_user_id ]

    # 取り消し済み・待機していないものは取り消せない。
    post cancel_path(job)
    assert_response :conflict

    # 文字起こしは既存の再試行でそのまま再開できる。
    post "/api/v1/organizations/#{@organization.id}/ai_audio_jobs/#{job.id}/retry_transcription"
    assert_response :accepted
    assert_equal [ "queued", "queued" ], [ batch.reload.state, waiting.reload.transcription_state ]
    # 全体補正も一緒に待機へ戻る。
    assert_equal [ "waiting", nil ], review_state(job)
  end

  test "再試行待ちと、他のメンバーの処理は取り消せない" do
    job = create_job!
    batch = job.ai_audio_transcription_batches.create!(position: 1, duration_ms: 1000, state: "queued",
      parts: [ { "start_ms" => 0, "end_ms" => 1000, "source_start_ms" => 0, "source_end_ms" => 1000 } ],
      segment_ids: [ job.ai_audio_segments.sole.id ], available_at: 1.minute.from_now)
    post cancel_path(job)
    assert_response :conflict
    assert_equal "queued", batch.reload.state

    other = User.where.not(id: @actor.id).first
    other_membership = @organization.organization_memberships.find_by(user: other) ||
      @organization.organization_memberships.create!(user: other, role: :member)
    job.update!(organization_membership: other_membership)
    post cancel_path(job)
    assert_response :not_found
  end

  private

  def connection
    ApplicationRecord.connection
  end

  def review_state(job)
    connection.select_rows("SELECT state, error_code FROM ai_audio_collection_reviews WHERE audio_job_id = #{job.id}").sole
  end

  def cancel_path(job)
    "/api/v1/organizations/#{@organization.id}/ai_audio_jobs/#{job.id}/cancel_quota_wait"
  end

  def create_job!
    source = @organization.drive_items.create!(name: SecureRandom.hex(8), owner_user: @actor, item_type: :file,
      extension: "wav", storage_key: "#{SecureRandom.uuid}.wav", content_type: "audio/wav")
    folder = @organization.drive_items.create!(name: SecureRandom.hex(4), owner_user: @actor, item_type: :directory)
    job = AiAudioJob.create!(organization: @organization, organization_membership: @membership,
      source: source, output_folder: folder, submission_id: SecureRandom.uuid, state: "completed", cloud_transcription_provider: "gemini_transcribe",
      processing_options: { "transcription" => "cloud", "gemini" => true })
    create_segment!(job, 1)
    job
  end

  def create_segment!(job, position)
    item = @organization.drive_items.create!(name: "segment_00#{position}", owner_user: @actor, item_type: :file,
      parent: job.output_folder, extension: "mp3", storage_key: "#{SecureRandom.uuid}.mp3", content_type: "audio/mpeg",
      file_hash: "b" * 64)
    segment = job.ai_audio_segments.create!(drive_item: item, position: position, start_ms: (position - 1) * 1000, end_ms: position * 1000)
    segment.create_ai_audio_analysis!(transcription_state: "succeeded", transcription_method: "cloud",
      source_sha256: item.file_hash, transcription: "到着です。")
    segment
  end
end
