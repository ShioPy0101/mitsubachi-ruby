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
    # Go の migration 0006 と同じ契約（利用枠待ちの全体補正だけを取り消す）。
    connection.execute(<<~SQL)
      CREATE OR REPLACE FUNCTION cancel_ai_audio_collection_quota_wait(job_id bigint) RETURNS boolean
      LANGUAGE sql AS $$
        WITH changed AS (
          UPDATE ai_audio_collection_reviews
             SET state = 'failed', error_code = 'review_cancelled', next_attempt_at = NULL, updated_at = now()
           WHERE audio_job_id = job_id AND state = 'waiting' AND error_code = 'quota_waiting'
          RETURNING 1)
        SELECT EXISTS (SELECT 1 FROM changed);
      $$;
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
    # 駅名の意思決定は別の枠を使う別のリクエストなので、文章生成の実績に足さない。
    audit!(sent, "stage_saved", "decision_id" => "d1", "stage" => "station_names", "request_count" => 1, "input_tokens" => 7000,
      "output_tokens" => 0, "gateway_request_id" => "g9", "submission_id" => first_upload)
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

  test "スキップは失敗と別の列に理由とともに返し、件数の上限も失敗と分ける" do
    @actor.update!(role: :system_admin)
    sign_in_with_magic_link(@actor)
    upload = SecureRandom.uuid
    failed = create_job!(submission_id: upload)
    review!(failed, "failed", error_code: "review_provider_failed")
    connection.execute("UPDATE ai_audio_collection_reviews SET updated_at = now() - interval '1 day' WHERE audio_job_id = #{failed.id}")
    limit = AiMaterials::CollectionReviewBoard::FINISHED_LIMIT
    skipped = Array.new(limit + 1) { create_job!(submission_id: upload) }
    # 理由は Go が記録した値をそのまま返す。記録の無い以前の行も、スキップとして返す。
    skipped.each_with_index { |job, index| review!(job, "skipped", error_code: index.zero? ? nil : "review_no_segments") }
    connection.execute("UPDATE ai_audio_collection_reviews SET updated_at = now() + interval '1 minute' WHERE audio_job_id = #{skipped.first.id}")

    get PATH, params: { submission_id: upload }
    assert_response :ok
    lanes = response.parsed_body.dig("data", "lanes")
    assert_equal [ failed.id ], lanes.fetch("failed").map { it["audio_job_id"] }
    cards = lanes.fetch("skipped")
    assert_equal limit, cards.size
    assert_equal [ skipped.first.id, "skipped", nil ], cards.first.values_at("audio_job_id", "state", "error_code")
    assert_equal [ "review_no_segments" ], cards.drop(1).pluck("error_code").uniq
    assert_empty lanes.except("failed", "skipped").values.flatten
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

  test "利用枠の回復待ちを取り消すと、取り消しとして履歴に移り、監査に残る" do
    @actor.update!(role: :system_admin)
    sign_in_with_magic_link(@actor)
    upload = SecureRandom.uuid
    waiting = create_job!(submission_id: upload)
    held = create_job!(submission_id: upload)
    review!(waiting, "waiting", next_attempt_at: 9.hours.from_now, error_code: "quota_waiting")
    review!(held, "waiting", next_attempt_at: 1.minute.from_now, error_code: "retry_scheduled")

    post "#{PATH}/jobs/#{waiting.id}/cancel_quota_wait"
    assert_response :accepted
    assert_equal [ "review" ], response.parsed_body.dig("data", "cancelled_stages")
    get PATH
    lanes = response.parsed_body.dig("data", "lanes")
    refute_includes lanes.values_at("queued", "quota_wait", "retry_wait").flatten.map { it["audio_job_id"] }, waiting.id
    finished = lanes.fetch("failed").find { it["audio_job_id"] == waiting.id }
    assert_equal "review_cancelled", finished["error_code"]
    event = AiAuditEvent.find_by!(audio_job_id: waiting.id, event: "quota_wait_cancelled")
    assert_equal [ "quota_wait", @actor.id, "system_admin" ], [ event.operation, event.actor_user_id, event.details["cancelled_by"] ]

    # 提供元の障害による再試行待ちは取り消さない。取り消し済みのものも二度は取り消さない。
    post "#{PATH}/jobs/#{held.id}/cancel_quota_wait"
    assert_response :conflict
    post "#{PATH}/jobs/#{waiting.id}/cancel_quota_wait"
    assert_response :conflict
    post "#{PATH}/jobs/0/cancel_quota_wait"
    assert_response :not_found
  end

  test "システム管理者以外は利用枠待ちを取り消せない" do
    @membership.update!(role: :organization_admin)
    sign_in_with_magic_link(@actor)
    job = create_job!(submission_id: SecureRandom.uuid)
    review!(job, "waiting", next_attempt_at: 9.hours.from_now, error_code: "quota_waiting")
    post "#{PATH}/jobs/#{job.id}/cancel_quota_wait"
    assert_response :forbidden
    assert_equal "waiting", connection.select_value("SELECT state FROM ai_audio_collection_reviews WHERE audio_job_id = #{job.id}")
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
