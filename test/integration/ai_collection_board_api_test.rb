require "test_helper"

class AiCollectionBoardApiTest < ActionDispatch::IntegrationTest
  PATH = "/api/v1/system_admin/ai_collection_board"

  setup do
    @actor = users(:one)
    @organization = organizations(:one)
    @membership = @actor.active_membership_for(@organization)
    connection.execute(<<~SQL) unless connection.data_source_exists?("ai_audio_collection_reviews")
      CREATE TABLE ai_audio_collection_reviews (audio_job_id bigint PRIMARY KEY, state text NOT NULL DEFAULT 'waiting',
        lease_token text, lease_expires_at timestamptz, input jsonb, result jsonb, error_code text,
        created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now(),
        next_attempt_at timestamptz, retry_count integer NOT NULL DEFAULT 0, stage_progress jsonb);
    SQL
  end

  test "システム管理者以外は参照できない" do
    @membership.update!(role: :organization_admin)
    sign_in_with_magic_link(@actor)
    get PATH
    assert_response :forbidden
  end

  test "ファイル単位では既存の状態から列を決め、送信判断と推定・実績のトークンを返す" do
    @actor.update!(role: :system_admin)
    sign_in_with_magic_link(@actor)
    first_upload, second_upload = SecureRandom.uuid, SecureRandom.uuid
    queued = create_job!(submission_id: first_upload, transcript: "あ" * 30)
    held = create_job!(submission_id: second_upload)
    sent = create_job!(submission_id: first_upload)
    waiting = create_job!(submission_id: second_upload)
    done = create_job!(submission_id: first_upload)
    review!(queued, "waiting")
    review!(held, "waiting", next_attempt_at: 1.minute.from_now, error_code: "review_provider_failed")
    review!(sent, "running")
    review!(waiting, "waiting", next_attempt_at: 5.minutes.from_now, error_code: "quota_waiting")
    review!(done, "succeeded")
    audit!(sent, "dispatched", "decision_id" => "d1", "reason" => "window", "waited_ms" => 5000, "review_count" => 2,
      "submission_id" => first_upload)
    audit!(done, "dispatched", "decision_id" => "d1", "reason" => "window", "waited_ms" => 5000, "review_count" => 2,
      "submission_id" => first_upload)
    audit!(sent, "stage_saved", "decision_id" => "d1", "request_count" => 1, "input_tokens" => 900, "output_tokens" => 400,
      "gateway_request_id" => "g1", "submission_id" => first_upload)
    audit!(done, "stage_saved", "decision_id" => "d1", "request_count" => 0, "gateway_request_id" => "g1", "submission_id" => first_upload)

    get PATH
    assert_response :ok
    assert_equal "private, no-store", response.headers["Cache-Control"]
    lanes = response.parsed_body.dig("data", "lanes")
    assert_equal [ queued.id ], lanes.fetch("queued").map { it["audio_job_id"] }
    assert_equal [ held.id ], lanes.fetch("retry_wait").map { it["audio_job_id"] }
    assert_equal [ waiting.id ], lanes.fetch("quota_wait").map { it["audio_job_id"] }
    assert_equal [ done.id ], lanes.fetch("succeeded").map { it["audio_job_id"] }
    card = lanes.fetch("processing").sole
    assert_equal [ sent.id, "window", 5000 ], [ card["audio_job_id"], card.dig("decision", "reason"), card.dig("decision", "waited_ms") ]
    assert_equal({ "input" => 900, "output" => 400, "requests" => 1 }, card["actual_tokens"])
    # 推定は文字起こしのバイト数から（30 文字 × 3 バイト ÷ 3）。
    assert_equal 30, lanes.fetch("queued").sole["estimated_input_tokens"]
    assert_operator response.parsed_body.dig("data", "quota", "estimated_pending_input_tokens"), :>=, 30
    refute_includes response.body, "あああ"

    get PATH, params: { submission_id: second_upload }
    assert_equal [ held.id, waiting.id ].sort, response.parsed_body.dig("data", "lanes").values.flatten.map { it["audio_job_id"] }.sort
  end

  test "リクエスト単位では送信判断ごとに、まとめたアップロード数と保存結果を返す" do
    @actor.update!(role: :system_admin)
    sign_in_with_magic_link(@actor)
    uploads = [ SecureRandom.uuid, SecureRandom.uuid ]
    jobs = uploads.map { create_job!(submission_id: it) }
    jobs.each { review!(it, "succeeded") }
    jobs.each_with_index do |job, index|
      audit!(job, "dispatched", "decision_id" => "d2", "reason" => "capacity", "waited_ms" => 1200, "review_count" => 2,
        "segment_count" => 2, "estimated_bytes" => 3000, "submission_id" => uploads[index])
    end
    audit!(jobs.first, "stage_saved", "decision_id" => "d2", "request_count" => 1, "input_tokens" => 1100,
      "output_tokens" => 600, "gateway_request_id" => "g2", "submission_id" => uploads.first)

    get PATH, params: { view: "requests" }
    assert_response :ok
    request = response.parsed_body.dig("data", "requests").sole
    assert_equal [ "d2", "capacity", 2, 2, 1000 ],
      request.values_at("decision_id", "reason", "review_count", "submission_count", "estimated_input_tokens")
    assert_equal({ "input" => 1100, "output" => 600 }, request["actual_tokens"])
    assert_equal [ "g2" ], request["gateway_request_ids"]
    assert_equal [ true, false ], request["reviews"].map { it["saved"] }
  end

  test "不正な絞り込みは拒否する" do
    @actor.update!(role: :system_admin)
    sign_in_with_magic_link(@actor)
    get PATH, params: { organization_id: "x" }
    assert_response :unprocessable_entity
  end

  private

  def connection
    ApplicationRecord.connection
  end

  def create_job!(submission_id:, transcript: "")
    source = @organization.drive_items.create!(name: SecureRandom.hex(8), owner_user: @actor, item_type: :file,
      extension: "wav", storage_key: "#{SecureRandom.uuid}.wav", content_type: "audio/wav")
    folder = @organization.drive_items.create!(name: SecureRandom.hex(4), owner_user: @actor, item_type: :directory)
    item = @organization.drive_items.create!(name: "segment_001", owner_user: @actor, item_type: :file,
      parent: folder, extension: "mp3", storage_key: "#{SecureRandom.uuid}.mp3", content_type: "audio/mpeg", file_hash: "b" * 64)
    job = AiAudioJob.create!(organization: @organization, organization_membership: @membership,
      source: source, output_folder: folder, submission_id: submission_id, state: "completed")
    segment = job.ai_audio_segments.create!(drive_item: item, position: 1, start_ms: 0, end_ms: 1000)
    segment.create_ai_audio_analysis!(transcription_state: "succeeded", transcription_method: "browser",
      source_sha256: item.file_hash, transcription: transcript)
    job
  end

  def review!(job, state, next_attempt_at: nil, error_code: nil)
    connection.exec_insert(<<~SQL, "test", [ job.id, state, next_attempt_at, error_code ])
      INSERT INTO ai_audio_collection_reviews (audio_job_id, state, next_attempt_at, error_code) VALUES ($1, $2, $3, $4)
    SQL
  end

  def audit!(job, event, details)
    AiAuditEvent.create!(organization: @organization, audio_job_id: job.id, event: event, operation: "collection_review", details: details)
  end
end
