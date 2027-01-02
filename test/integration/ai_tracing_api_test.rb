require "test_helper"

class AiTracingApiTest < ActionDispatch::IntegrationTest
  JOBS = "/api/v1/system_admin/ai_processing_jobs"
  REQUESTS = "/api/v1/system_admin/ai_requests"
  REPEATED = "次の電車は当駅止まりです。"

  setup do
    @actor = users(:one)
    @organization = organizations(:one)
    @membership = @actor.active_membership_for(@organization)
    connection.execute(<<~SQL) unless connection.data_source_exists?("ai_audio_collection_reviews")
      CREATE TABLE ai_audio_collection_reviews (audio_job_id bigint PRIMARY KEY, state text NOT NULL DEFAULT 'waiting',
        lease_token text, lease_expires_at timestamptz, input jsonb, result jsonb, error_code text,
        updated_at timestamptz NOT NULL DEFAULT now(), next_attempt_at timestamptz, retry_count integer NOT NULL DEFAULT 0, stage_progress jsonb);
    SQL
    @actor.update!(role: :system_admin)
    @file_storage_root = Rails.configuration.x.file_storage_root
    Rails.configuration.x.file_storage_root = Dir.mktmpdir
    # ログインの回数制限はテストの間も数えられる。
    Rails.cache.clear
    sign_in_with_magic_link(@actor)
  end

  teardown do
    FileUtils.remove_entry(Rails.configuration.x.file_storage_root)
    Rails.configuration.x.file_storage_root = @file_storage_root
  end

  test "システム管理者以外は処理履歴・リクエスト履歴・本文のどれも読めず、閲覧の記録も残らない" do
    request, job = unusable_request!
    @actor.update!(role: :member)
    @membership.update!(role: :organization_admin)
    [ JOBS, "#{JOBS}/#{job.id}", "#{JOBS}/#{job.id}/transcripts", REQUESTS, "#{REQUESTS}/t#{request.id}", "#{REQUESTS}/t#{request.id}/content/raw" ].each do |path|
      get path
      assert_response :forbidden, path
    end
    assert_not OperationLog.exists?(operation_type: %w[ai_request.content_viewed ai_job.transcripts_viewed])
  end

  test "提供元がHTTP 200で途中終了した応答を、別々のステータスと保存済みの本文で調べられる" do
    request, job = unusable_request!

    get REQUESTS, params: { request_id: request.id }
    assert_response :ok
    assert_equal "private, no-store", response.headers["Cache-Control"]
    refute_includes response.body, REPEATED, "一覧に本文を含めない"
    row = response.parsed_body["data"].sole
    assert_equal [ "t#{request.id}", "transcription", "gemini", "gemini-transcribe-1", 89_971, 31_965 ],
      row.values_at("key", "operation", "provider", "model", "input_tokens", "output_tokens")
    assert_equal({ "provider_http" => 200, "provider_state" => "incomplete", "provider_state_absent" => nil, "gateway_http" => 422, "gateway_verdict" => "unusable",
      "failure_code" => "provider_incomplete_transcription", "failure_class" => "provider_contract", "adoption" => "not_saved" }, row["statuses"])
    assert_equal [ [ job.id, "failed" ] ], row["jobs"].map { it.values_at("id", "outcome") }

    get "#{REQUESTS}/t#{request.id}"
    assert_response :ok
    refute_includes response.body, REPEATED
    detail = response.parsed_body["data"]
    assert_equal "status", detail.dig("validation", "issues", 0, "path")
    assert_equal({ "available" => false, "reason" => "audio_not_stored" }, detail.dig("content", "request"))
    assert_equal({ "available" => false, "reason" => "refused_by_gateway" }, detail.dig("content", "parsed"))
    assert_equal request.unusable["body"].length, detail.dig("content", "raw", "characters")
    assert_equal [ false, 3_598_769 ], detail["audio"].values_at("stored", "request_ms")
    assert_equal [ job.id, job.source_id, 1 ], detail.dig("audio", "batches", 0).then { [ it["audio_job_id"], it["source_id"], it["parts"].size ] }

    get "#{REQUESTS}/t#{request.id}/content/raw"
    assert_equal request.unusable["body"], response.parsed_body.dig("data", "content"), "受け取ったままで、整形しない"
    get "#{REQUESTS}/t#{request.id}/content/text"
    text = response.parsed_body["data"]
    assert_equal "raw_answer", text["basis"]
    repeated = text.dig("repetition", "repeated", 0)
    assert_equal [ REPEATED, 1020 ], repeated.values_at("text", "count")
    assert_in_delta 1020 * REPEATED.length * 100.0 / text["characters"], repeated["share_percent"], 0.01

    logs = OperationLog.where(operation_type: "ai_request.content_viewed").order(:id)
    assert_equal %w[raw text], logs.map { it.metadata["part"] }
    assert_equal [ [ @actor.id, @organization.id, "t#{request.id}" ] ], logs.map { [ it.actor_user_id, it.organization_id, it.metadata["ai_request_key"] ] }.uniq
  end

  test "本文のダウンロードは添付で返し、閲覧と区別して記録する。記録できなければ返さない" do
    request, = unusable_request!
    get "#{REQUESTS}/t#{request.id}/content/raw", params: { download: "1" }
    assert_response :ok
    assert_match(/attachment; filename="ai-request-t#{request.id}-raw.json"/, response.headers["Content-Disposition"])
    assert_equal request.unusable["body"], response.body.force_encoding("UTF-8")
    assert_equal 1, OperationLog.where(operation_type: "ai_request.content_downloaded").count

    original = OperationLogs::Recorder.method(:record!)
    OperationLogs::Recorder.define_singleton_method(:record!) { |**| nil }
    get "#{REQUESTS}/t#{request.id}/content/raw"
    assert_response :service_unavailable
    refute_includes response.body, REPEATED
  ensure
    OperationLogs::Recorder.define_singleton_method(:record!, original) if original
  end

  test "成功した文字起こしは生の応答を持たないことを示し、解析後の内容を生の応答として返さない" do
    job = create_job!
    batch = batch!(job, state: "completed")
    request = request!([ batch ], outcome: "answered",
      response: { pieces: [ { text: "東京", start_ms: 0, end_ms: 500 } ], no_speech: false, provider_times: "provider" })
    batch.update!(ai_audio_transcription_request: request)

    get "#{REQUESTS}/t#{request.id}"
    detail = response.parsed_body["data"]
    assert_equal({ "available" => false, "reason" => "success_not_stored" }, detail.dig("content", "raw"))
    assert_equal [ "answered", "saved", nil, nil ], detail["statuses"].values_at("gateway_verdict", "adoption", "provider_http", "provider_state")
    get "#{REQUESTS}/t#{request.id}/content/raw"
    assert_equal({ "available" => false, "reason" => "success_not_stored" }, response.parsed_body["data"])
    get "#{REQUESTS}/t#{request.id}/content/text"
    assert_equal [ "東京", "gateway_pieces" ], response.parsed_body["data"].values_at("content", "basis")
  end

  test "応答から除いた異常反復は範囲と根拠を詳細に示し、反復した文は閲覧を記録して返す" do
    job = create_job!
    job.ai_audio_segments.sole.ai_audio_analysis.update!(transcription: "")
    batch = batch!(job, state: "completed")
    pattern = %w[次は 終点 です]
    repetition = { first_index: 1, last_index: 90, pattern: pattern, repeats: 30, removed_words: 90, timed_words: 90, short_words: 89,
      reasons: [ "short_words" ], provider_start_ms: 100, provider_end_ms: 190, batch_ids: [ batch.id ] }
    share = { status: "partial", reasons: [ "repetition" ], missing: [ [ 100, 1000 ] ] }
    request = request!([ batch ], outcome: "answered", response: { pieces: [ { text: "東京" } ], no_speech: false, provider_times: "provider", provider_state: "incomplete" },
      recovery: { provider_state: "incomplete", pieces_before: 91, pieces_after: 1, repetitions: [ repetition ], batches: [ { batch_id: batch.id, words: 1, **share } ] })
    batch.update!(ai_audio_transcription_request: request, results: { recovery: { **share, gaps: [] } })

    get "#{REQUESTS}/t#{request.id}"
    assert_response :ok
    refute_includes response.body, pattern.first, "詳細に本文を含めない"
    detail = response.parsed_body["data"]
    assert_equal repetition.except(:pattern).merge(pattern_words: 3).as_json, detail.dig("recovery", "repetitions").sole
    assert_equal [ [ batch.id, "partial" ] ], detail.dig("recovery", "batches").map { it.values_at("batch_id", "status") }
    assert_equal({ "available" => true }, detail.dig("content", "recovery"))
    get "#{REQUESTS}/t#{request.id}/content/recovery"
    assert_equal pattern, JSON.parse(response.parsed_body.dig("data", "content")).dig("repetitions", 0, "pattern")
    assert_equal [ "recovery" ], OperationLog.where(operation_type: "ai_request.content_viewed").map { it.metadata["part"] }

    get "#{JOBS}/#{job.id}"
    assert_equal [ "succeeded", "transcript_partially_missing" ], stage(response.parsed_body["data"], "transcription").values_at("status", "reason")
    get "#{JOBS}/#{job.id}/transcripts"
    assert_equal [ true, "" ], response.parsed_body["data"].sole.values_at("transcript_missing", "assigned"), "空の文を無音と示さない"

    whole = request!([ batch ], outcome: "answered", response: { pieces: [], no_speech: true, provider_times: "provider" })
    get "#{REQUESTS}/t#{whole.id}"
    assert_equal [ nil, "nothing_removed" ], response.parsed_body["data"].then { [ it["recovery"], it.dig("content", "recovery", "reason") ] }
  end

  test "まとめて送った文章補正は1回の呼び出しとして数え、運んだすべてのジョブからたどれる" do
    first, second = create_job!, create_job!
    gateway = SecureRandom.uuid
    post_event = audit!(first, "provider_post", stage: "text", provider_posts: [ { destination: "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.1-flash-lite:generateContent",
      sent_at: "2026-12-28T00:00:00.000Z", responded_at: "2026-12-28T00:00:02.500Z", gateway_request_id: gateway, provider_request_id: "p-1", status: 200,
      body: { contents: [ "秘密の本文" ] }, response: '{"candidates":[{"content":{"parts":[{"text":"補正した文"}]},"finishReason":"STOP"}]}' } ])
    audit!(first, "stage_saved", stage: "text", gateway_request_id: gateway, saved_count: 1, input_tokens: 90, output_tokens: 40, model: "gemini-3.1-flash-lite", decision_id: "d1", aggregate_size: 2)
    audit!(second, "stage_saved", stage: "text", gateway_request_id: gateway, saved_count: 0, model: "gemini-3.1-flash-lite", decision_id: "d1", aggregate_size: 2)

    [ first, second ].each do |job|
      get REQUESTS, params: { audio_job_id: job.id }
      row = response.parsed_body["data"].sole
      assert_equal [ "p#{post_event.id}.0", 2500, "provider", 90, "partly_saved" ],
        [ *row.values_at("key", "elapsed_ms", "elapsed_basis", "input_tokens"), row.dig("statuses", "adoption") ]
      assert_equal [ first.id, second.id ], row["jobs"].map { it["id"] }.sort
      refute_includes response.body, "秘密の本文"
      refute_includes response.body, "補正した文"
    end
    get "#{REQUESTS}/p#{post_event.id}.0"
    assert_equal({ "id" => "d1", "size" => 2 }, response.parsed_body.dig("data", "dispatch"))
    get "#{REQUESTS}/p#{post_event.id}.0/content/request"
    assert_includes response.parsed_body.dig("data", "content"), "秘密の本文"
    get "#{REQUESTS}/p#{post_event.id}.0/content/text"
    assert_equal "補正した文", response.parsed_body.dig("data", "content")

    # 監査ログの詳細から送信本文を見たときも、同じように記録する。
    assert_difference -> { OperationLog.where(operation_type: "ai_request.content_viewed").count } do
      get "/api/v1/system_admin/ai_audit_events/#{post_event.id}"
      assert_includes response.body, "秘密の本文"
    end

    # 監査ログの一覧にも、送信本文と生の応答を載せない。
    get "/api/v1/system_admin/ai_audit_events", params: { audio_job_id: first.id }
    refute_includes response.body, "秘密の本文"
    refute_includes response.body, "補正した文"
  end

  test "1つのGatewayリクエストの中の呼び出しを、それぞれの結果・理由・状態・使用量で示す" do
    job = create_job!
    gateway = SecureRandom.uuid
    answer = '{"candidates":[{"content":{"parts":[{"text":"補正した文"}]},"finishReason":"STOP"}]}'
    event = audit!(job, "provider_post", stage: "text", provider_posts: [
      provider_call(429, gateway, verdict: "provider_error"),
      provider_call(200, gateway, verdict: "answered", provider_state: "STOP", input_tokens: 9, output_tokens: 4, response: answer) ])
    audit!(job, "stage_saved", stage: "text", gateway_request_id: gateway, saved_count: 1, input_tokens: 90, output_tokens: 40, model: "gemini-3.1-flash-lite")
    refused, used = [ 0, 1 ].map { |index| request_row("p#{event.id}.#{index}") }
    assert_equal [ 429, nil, "provider_error", nil, "not_saved" ], refused["statuses"].values_at("provider_http", "provider_state", "gateway_verdict", "failure_code", "adoption")
    assert_equal [ 200, "STOP", "answered", nil, "saved" ], used["statuses"].values_at("provider_http", "provider_state", "gateway_verdict", "failure_code", "adoption")
    assert_equal [ [ nil, nil ], [ 9, 4 ] ], [ refused, used ].map { it.values_at("input_tokens", "output_tokens") }
    assert_equal [ { "position" => 1, "count" => 2 }, { "position" => 2, "count" => 2 } ], [ refused, used ].map { it["gateway_call"] }

    # 後の呼び出しの応答が使えなかった理由と本文を、前の呼び出しのものにしない。
    gateway = SecureRandom.uuid
    event = audit!(job, "provider_post", stage: "text", provider_posts: [ provider_call(503, gateway, verdict: "provider_error"),
      provider_call(200, gateway, verdict: "unusable", failure_code: "provider_output_truncated", provider_state: "MAX_TOKENS", validation: { stage: "provider_state" }) ])
    audit!(job, "provider_response", stage: "text", gateway_request_id: gateway, failure_code: "provider_output_truncated", provider_status: 200,
      validation: { stage: "provider_state" }, provider_response: "途中までの応答")
    audit!(job, "failed", gateway_request_id: gateway, failure_source: "gemini", failure_code: "provider_output_truncated", failure_class: "provider_contract", gateway_status: 422)
    refused, unusable = [ 0, 1 ].map { |index| request_row("p#{event.id}.#{index}") }
    assert_equal [ nil, nil, nil, false ], [ *refused["statuses"].values_at("failure_code", "failure_class"), refused["validation"], refused.dig("content", "raw", "available") ]
    assert_equal [ "provider_output_truncated", "provider_contract", "MAX_TOKENS", { "stage" => "provider_state" }, true ],
      [ *unusable["statuses"].values_at("failure_code", "failure_class", "provider_state"), unusable["validation"], unusable.dig("content", "raw", "available") ]
  end

  test "呼び出しが失敗したままGatewayが成功を返しても、その呼び出しを成功や採用にしない" do
    job = create_job!
    gateway = SecureRandom.uuid
    event = audit!(job, "provider_post", stage: "station_names", provider_posts: [
      provider_call(200, gateway, verdict: "unusable", failure_code: "provider_invalid_decisions", provider_state_absent: true, response: "{}") ])
    audit!(job, "stage_saved", stage: "station_names", gateway_request_id: gateway, model: "decision-1", input_tokens: 5)
    row = request_row("p#{event.id}.0")
    assert_equal [ "unusable", "provider_invalid_decisions", nil, true, "not_saved" ],
      row["statuses"].values_at("gateway_verdict", "failure_code", "provider_state", "provider_state_absent", "adoption")
    assert_nil row["input_tokens"]
    get "#{REQUESTS}/p#{event.id}.0/content/raw"
    assert_equal "{}", response.parsed_body.dig("data", "content")
  end

  test "呼び出しごとの結果を残す前の記録では、全体の理由を最後の呼び出しだけに付け、前の応答の採否は推測しない" do
    job = create_job!
    gateway = SecureRandom.uuid
    event = audit!(job, "failed", operation: "summary", gateway_request_id: gateway, failure_source: "gemini", failure_code: "provider_invalid_json",
      provider_posts: [ provider_call(200, gateway), provider_call(200, gateway) ])
    first, last = [ 0, 1 ].map { |index| request_row("p#{event.id}.#{index}")["statuses"].values_at("gateway_verdict", "failure_code", "adoption") }
    assert_equal [ "undetermined", nil, nil ], first
    assert_equal %w[unusable provider_invalid_json not_saved], last

    # Mitsubachi が保存できなかったことは、提供元や Gateway の失敗ではない。
    gateway = SecureRandom.uuid
    event = audit!(job, "failed", operation: "summary", gateway_request_id: gateway, failure_source: "mitsubachi", failure_code: "save_failed",
      provider_posts: [ provider_call(200, gateway) ])
    assert_equal [ "answered", nil, "rejected" ], request_row("p#{event.id}.0")["statuses"].values_at("gateway_verdict", "failure_code", "adoption")
  end

  test "採用した文字起こしの受け取ったままの応答をファイルから読み、消える期限を示さない" do
    job = create_job!(provider: "gemini_transcribe")
    batch = batch!(job, state: "running")
    body = JSON.generate(status: "completed", unknown: "解析で失われる項目", steps: [])
    id = record_answer!(batch, body)
    request = AiAudioTranscriptionRequest.find(id)
    refute_includes request.attributes.to_json, "解析で失われる項目"
    get "#{REQUESTS}/t#{id}"
    raw = response.parsed_body.dig("data", "content", "raw")
    assert_equal [ true, body.bytesize, nil ], raw.values_at("available", "bytes", "expires_at")
    assert_difference -> { OperationLog.where(operation_type: "ai_request.content_downloaded").count } do
      get "#{REQUESTS}/t#{id}/content/raw", params: { download: "1" }
      assert_equal body, response.body.force_encoding("UTF-8")
    end
    FileUtils.rm(AiMaterials::ProviderAnswerFile.path(request.raw_answer["storage_key"]))
    get "#{REQUESTS}/t#{id}/content/raw"
    assert_equal({ "available" => false, "reason" => "file_missing" }, response.parsed_body["data"])
  end

  test "期限を過ぎた本文だけを消し、記録・解析結果・判定は残して、消したことを示す" do
    job = create_job!(provider: "gemini_transcribe")
    batch = batch!(job, state: "running")
    transcription = record_answer!(batch, "{}")
    unusable, = unusable_request!
    gateway = SecureRandom.uuid
    used = audit!(job, "provider_post", stage: "text", provider_posts: [ provider_call(200, gateway, verdict: "answered", provider_state: "STOP", response: "採用した応答") ])
    refused = audit!(job, "provider_response", stage: "text", gateway_request_id: SecureRandom.uuid, failure_code: "provider_invalid_json", provider_state: "STOP", provider_response: "使えない応答")
    kept = audit!(job, "provider_post", stage: "text", provider_posts: [ provider_call(200, SecureRandom.uuid, verdict: "answered", response: "新しい応答") ])
    analysis = job.ai_audio_segments.first.ai_audio_analysis
    analysis.update_columns(retained_response: { operation: "transcription", provider_response: "素材の応答", partial: true, recorded_at: 31.days.ago.iso8601,
      result: { chunks: 2, chunks_done: 1, provider_posts: [ { body: "重複" } ] } })
    analysis_time = analysis.reload.updated_at
    expired = [ [ AiAudioTranscriptionRequest, transcription, 15 ], [ AiAudioTranscriptionRequest, unusable.id, 15 ], [ AiAuditEvent, used.id, 15 ], [ AiAuditEvent, refused.id, 15 ] ]
    expired.each { |model, id, days| model.where(id: id).update_all(created_at: days.days.ago) }
    content = ->(key, part = "raw") { get("#{REQUESTS}/#{key}/content/#{part}"); response.parsed_body["data"].values_at("available", "reason") }

    assert_no_difference [ -> { AiAuditEvent.count }, -> { AiAudioTranscriptionRequest.count } ] do
      AiMaterials::ContentRetention.new.call
    end
    assert_equal [ [ false, "expired" ] ] * 2, [ content.("p#{used.id}.0"), content.("p#{used.id}.0", "request") ]
    # 採用しなかった応答は30日まで残る。
    assert_equal [ true, nil ], content.("t#{unusable.id}")
    assert_equal "使えない応答", refused.reload.details["provider_response"]
    assert_equal "新しい応答", kept.reload.details.dig("provider_posts", 0, "response")
    # 貸し出し直しに使う解析結果、状態、再開に使う途中の結果は残る。
    assert_equal "東京", AiAudioTranscriptionRequest.find(transcription).response.dig("pieces", 0, "text")
    assert_equal %w[STOP answered], request_row("p#{used.id}.0")["statuses"].values_at("provider_state", "gateway_verdict")
    analysis.reload
    assert_equal [ false, { "chunks" => 2, "chunks_done" => 1 }, analysis_time ],
      [ analysis.retained_response.key?("provider_response"), analysis.retained_response["result"], analysis.updated_at ]

    AiMaterials::ContentRetention.new(now: 16.days.from_now).call
    assert_equal [ false, "expired" ], content.("t#{unusable.id}")
    refute refused.reload.details.key?("provider_response")
    assert_equal %w[incomplete provider_incomplete_transcription], request_row("t#{unusable.id}")["statuses"].values_at("provider_state", "failure_code")
    # 消し終えたものを、もう一度書き換えない。
    counts = AiMaterials::ContentRetention.new(now: 16.days.from_now).call
    assert_equal 0, counts.values_at(:audit_events, :refused_transcriptions, :retained_responses).sum
  end

  test "gzipにした生の応答は、期限の処理を何度行ってもファイルと控えが残り、画面から取得できる" do
    batch = batch!(create_job!(provider: "gemini_transcribe"), state: "running")
    body = JSON.generate(status: "completed", steps: [ { text: "受け取ったままの応答" } ])
    request = AiAudioTranscriptionRequest.find(record_answer!(batch, body))
    request.update_columns(created_at: 2.years.ago)
    # 日付のディレクトリも、要求の行を失ったファイルも、掃除の対象にしない。
    saved = AiMaterials::ProviderAnswerFile.path(request.raw_answer["storage_key"])
    old = AiMaterials::ProviderAnswerFile.root.join("20200101", "#{SecureRandom.uuid}.json.gz")
    FileUtils.mkdir_p(old.dirname)
    FileUtils.cp(saved, old)
    [ Time.current, 10.years.from_now ].each { |now| AiMaterials::ContentRetention.new(now: now).call }

    assert_path_exists saved
    assert_path_exists old
    assert_equal request.raw_answer, AiAudioTranscriptionRequest.find(request.id).raw_answer
    get "#{REQUESTS}/t#{request.id}/content/raw"
    assert_equal [ true, body ], response.parsed_body["data"].values_at("available", "content")
    get "#{REQUESTS}/t#{request.id}/content/raw", params: { download: "1" }
    assert_equal [ body, "application/json" ], [ response.body.dup.force_encoding("UTF-8"), response.media_type ]
  end

  test "使えなかった補正の応答は監査ログの一覧に載せず、リクエストの生の応答として読める" do
    job = create_job!
    gateway = SecureRandom.uuid
    post_event = audit!(job, "provider_post", stage: "station_names", provider_posts: [ { destination: "https://generativelanguage.googleapis.com/v1beta/decisions",
      sent_at: "2026-12-28T00:00:00Z", gateway_request_id: gateway, status: 200, body: {} } ])
    audit!(job, "provider_response", stage: "station_names", gateway_request_id: gateway, failure_code: "provider_invalid_decisions", provider_status: 200,
      validation: { stage: "content", detail: "answers_missing" }, provider_response: "読めない応答")
    audit!(job, "stage_saved", stage: "station_names", gateway_request_id: gateway, model: "decision-1", saved_count: 0)

    get "/api/v1/system_admin/ai_audit_events", params: { audio_job_id: job.id }
    refute_includes response.body, "読めない応答"
    assert(response.parsed_body["data"].any? { it.dig("details", "provider_response_saved") })
    get REQUESTS, params: { model: "decision-1", verdict: "unusable", stage: "station_names", operation: "collection_review" }
    row = response.parsed_body["data"].sole
    assert_equal [ "p#{post_event.id}.0", "provider_invalid_decisions", "not_saved" ], [ row["key"], row.dig("statuses", "failure_code"), row.dig("statuses", "adoption") ]
    get "#{REQUESTS}/#{row["key"]}"
    assert_equal "answers_missing", response.parsed_body.dig("data", "validation", "detail")
    get "#{REQUESTS}/#{row["key"]}/content/raw"
    assert_equal [ "読めない応答", "text" ], response.parsed_body["data"].values_at("content", "format")
    get "#{REQUESTS}/#{row["key"]}/content/text"
    assert_equal "no_text_in_answer", response.parsed_body.dig("data", "reason")
  end

  test "Gateway自身の計算は外部AIのリクエストに数えず、経過と監査ログに示し、渡した内容は閲覧を記録して返す" do
    job = create_job!
    gateway = SecureRandom.uuid
    post_event = audit!(job, "provider_post", stage: "station_names", provider_posts: [ { destination: "https://generativelanguage.googleapis.com/v1beta/decisions",
      sent_at: "2027-01-02T00:00:00Z", gateway_request_id: gateway, status: 200, verdict: "answered", body: {} } ])
    computation = { name: "station_correction", runtime: "durable_object", outcome: "failed", elapsed_ms: 120, model_wait_ms: 900, attempts: 2, request_bytes: 30,
      failures: [ { at: "2027-01-02T00:00:01Z", code: "object_reset", message: "reset" } ] }
    event = audit!(job, "computation", stage: "station_names", gateway_request_id: gateway, computation: computation, request: "計算へ渡した文字起こし")
    expected = JSON.parse(computation.to_json)

    get REQUESTS, params: { audio_job_id: job.id }
    assert_equal [ "p#{post_event.id}.0" ], response.parsed_body["data"].map { it["key"] }
    [ "#{JOBS}/#{job.id}", "#{REQUESTS}/p#{post_event.id}.0" ].each do |path|
      get path
      assert_response :ok
      refute_includes response.body, "計算へ渡した文字起こし"
      assert_equal expected, response.parsed_body.dig("data", "events").find { it["event"] == "computation" }.dig("details", "computation")
    end
    get "/api/v1/system_admin/ai_audit_events", params: { event: "computation" }
    refute_includes response.body, "計算へ渡した文字起こし"
    row = response.parsed_body["data"].sole
    assert_equal [ true, expected, [] ], [ row.dig("details", "request_saved"), row.dig("details", "computation"), row["provider_posts"] ]

    assert_difference -> { OperationLog.where(operation_type: "ai_request.content_viewed").count }, 1 do
      get "/api/v1/system_admin/ai_audit_events/#{event.id}"
    end
    assert_equal [ [], "計算へ渡した文字起こし" ], response.parsed_body.values_at("data", "computation_request")

    AiMaterials::ContentRetention.new(now: 13.days.from_now).call
    assert event.reload.details.key?("request")
    AiMaterials::ContentRetention.new(now: 15.days.from_now).call
    details = event.reload.details
    assert_equal [ false, true, expected ], [ details.key?("request"), details.key?("request_expired_at"), details["computation"] ]
    assert_equal 0, AiMaterials::ContentRetention.new(now: 15.days.from_now).call[:computation_requests]
  end

  test "提供元が拒んだ呼び出しは1件に数え、送る前にGatewayが断ったものは呼び出しに含めない" do
    job = create_job!
    gateway = SecureRandom.uuid
    2.times { audit!(job, "retry_scheduled", operation: "transcription", gateway_request_id: gateway, failure_source: "gemini", failure_code: "provider_error", provider_status: 503, gateway_status: 502) }
    audit!(job, "quota_waiting", operation: "transcription", gateway_request_id: SecureRandom.uuid, failure_source: "gateway", failure_code: "quota_rpm", gateway_status: 429)

    get REQUESTS, params: { audio_job_id: job.id }
    row = response.parsed_body["data"].sole
    assert_equal [ 503, 502, "provider_error", "not_saved" ], row["statuses"].values_at("provider_http", "gateway_http", "gateway_verdict", "adoption")
    get "#{REQUESTS}/#{row["key"]}/content/raw"
    assert_equal "error_body_not_stored", response.parsed_body.dig("data", "reason")
  end

  test "リクエスト履歴はサーバー側で絞り込み、頁に分け、不正な値は拒む" do
    older, job = unusable_request!
    newer, = unusable_request!
    get REQUESTS, params: { per_page: 1, page: 2, operation: "transcription" }
    assert_equal [ "t#{older.id}", 2, 2 ], [ response.parsed_body.dig("data", 0, "key"), *response.parsed_body["meta"].values_at("total_count", "total_pages") ]
    { gateway_request_id: older.gateway_request_id, batch_id: older.batch_ids.first, audio_job_id: job.id, submission_id: job.submission_id,
      source_name: job.source.name, request_id: "t#{older.id}" }.each do |name, value|
      get REQUESTS, params: { name => value }
      assert_equal [ "t#{older.id}" ], response.parsed_body["data"].map { it["key"] }, name
    end
    get REQUESTS, params: { from: 1.hour.from_now.iso8601 }
    assert_empty response.parsed_body["data"]
    get REQUESTS, params: { organization_id: organizations(:two).id }
    assert_empty response.parsed_body["data"]
    { request_id: "x", gateway_request_id: "1", audio_job_id: "abc", verdict: "ok", from: "昨日", batch_id: "0" }.each do |name, value|
      get REQUESTS, params: { name => value }
      assert_response :unprocessable_entity, name
    end
    [ "t0", "t#{newer.id + 1000}", "p1.0", "..%2f" ].each do |key|
      get "#{REQUESTS}/#{key}"
      assert_response :not_found, key
    end
    get "#{REQUESTS}/t#{older.id}/content/other"
    assert_response :not_found
  end

  test "処理履歴は状態・組織・素材名・要求から絞り込める" do
    request, failed = unusable_request!
    done = create_job!
    review!(done, "succeeded")
    waiting = create_job!
    review!(waiting, "waiting")
    get JOBS, params: { outcome: "failed" }
    assert_equal [ failed.id ], ids
    get JOBS, params: { outcome: "active" }
    assert_equal [ waiting.id ], ids
    get JOBS, params: { outcome: "completed", organization_id: @organization.id }
    assert_equal [ done.id ], ids
    { request_id: request.id, gateway_request_id: request.gateway_request_id, batch_id: request.batch_ids.first, submission_id: failed.submission_id,
      source_name: failed.source.name, audio_job_id: failed.id, model: "gemini-transcribe-1" }.each do |name, value|
      get JOBS, params: { name => value }
      assert_equal [ failed.id ], ids, name
    end
    get JOBS, params: { source_name: "%" }
    assert_empty ids, "LIKE の記号は文字として探す"
    row = begin
      get JOBS, params: { audio_job_id: failed.id }
      response.parsed_body["data"].sole
    end
    assert_equal [ @organization.name, @actor.email ], [ row.dig("organization", "name"), row.dig("user", "email") ]
    assert row["finished_at"]
    get JOBS, params: { outcome: "x" }
    assert_response :unprocessable_entity
    get "#{JOBS}/0"
    assert_response :not_found
  end

  test "失敗した文字起こしの後の工程は失敗ではなく未実行とし、関わったリクエストへつなぐ" do
    request, job = unusable_request!
    review!(job, "failed", error_code: "review_prerequisite_failed")
    get "#{JOBS}/#{job.id}"
    assert_response :ok
    refute_includes response.body, REPEATED
    data = response.parsed_body["data"]
    assert_equal({ "split" => "succeeded", "transcription" => "failed", "assignment" => "blocked", "text_correction" => "blocked",
      "proper_nouns" => "not_applicable", "naming" => "blocked", "tagging" => "not_applicable", "apply" => "blocked" }, stages(data))
    assert_equal "provider_incomplete_transcription", stage(data, "transcription")["reason"]
    assert_equal [ "t#{request.id}" ], data["requests"].map { it["key"] }
    assert_equal "t#{request.id}", data.dig("batches", 0, "request_key")
  end

  test "名前の工程は、反映が終わったことではなく、案の有無と付いた名前から決める" do
    materials = ->(proposed, renamed) { { total: 3, proposed: proposed, renamed: renamed, same: proposed - renamed } }
    finished = {
      { naming: { materials: materials.(3, 2), folder: "renamed" } } => [ "succeeded", nil ],
      { naming: { materials: materials.(3, 0), folder: "same" } } => %w[succeeded no_change],
      { naming: { materials: materials.(1, 1), folder: "renamed" } } => %w[partial some_without_title],
      { naming: { source: "renamed", folder: "no_title" } } => %w[partial some_without_title],
      { naming: { materials: materials.(0, 0), folder: "no_title" } } => %w[no_result no_title],
      # 対象ごとの結果を残す前の記録。変わっていない理由は分からない。フォルダの移動は命名の根拠にしない。
      { renamed_count: 1, folder_renamed: false } => [ "succeeded", nil ],
      { renamed_count: 0, folder_renamed: false, folder_moved: true } => %w[unrecorded naming_outcome_unrecorded]
    }
    finished.each do |details, expected|
      job = create_job!
      review!(job, "succeeded")
      audit!(job, "completed", segment_count: 1, **details)
      get "#{JOBS}/#{job.id}"
      assert_equal expected, stage(response.parsed_body["data"], "naming").values_at("status", "reason"), details.inspect
    end
  end

  test "名前を変えなかった理由を、利用者の指定・前の工程の失敗・設定・記録なしに分ける" do
    kept = create_job!(options: { "keep_names" => true })
    review!(kept, "succeeded")
    audit!(kept, "completed", renamed_count: 0, segment_count: 1, keep_names: true)
    # 元の名前は保つが、フォルダだけは内容から名付ける指定。
    folder_only = create_job!(options: { "keep_names" => true, "folder_mode" => "ai" })
    review!(folder_only, "succeeded")
    audit!(folder_only, "completed", keep_names: true, naming: { folder: "no_title" })
    failed = create_job!
    review!(failed, "failed", error_code: "review_provider_failed")
    split_only = create_job!(options: { "transcription" => "none", "gemini" => false })
    legacy = create_job!(processing_options: nil)
    expected = { kept => %w[not_applicable disabled_by_user], folder_only => %w[no_result no_title], failed => %w[blocked previous_stage],
      split_only => %w[not_applicable not_selected], legacy => [ "unrecorded", nil ] }
    expected.each do |job, result|
      get "#{JOBS}/#{job.id}"
      assert_equal result, stage(response.parsed_body["data"], "naming").values_at("status", "reason")
    end
    get "#{JOBS}/#{failed.id}"
    assert_equal %w[failed review_provider_failed], stage(response.parsed_body["data"], "text_correction").values_at("status", "reason")
    assert_equal "text_correction", stage(response.parsed_body["data"], "naming")["blocked_by"]
  end

  test "補正の応答に含まれなかった素材と、失敗したタグの呼び出しを、成功に含めない" do
    job = create_job!(options: { "auto_tagging" => true, "proper_noun_correction" => true })
    review!(job, "succeeded", stage_progress: { text: { complete: true }, stations: { skipped: "no_candidates" } })
    job.ai_audio_segments.first.ai_audio_analysis.update!(summary_state: "succeeded", summary: { correction_status: "not_applied" })
    audit!(job, "provider_post", stage: "station_names", provider_posts: [ provider_call(503, verdict: "provider_error", failure_code: "provider_error") ])
    audit!(job, "completed", segment_count: 1)
    get "#{JOBS}/#{job.id}"
    data = response.parsed_body["data"]
    assert_equal %w[no_result unanswered_materials], stage(data, "text_correction").values_at("status", "reason")
    assert_equal %w[failed tag_call_failed], stage(data, "tagging").values_at("status", "reason")
  end

  test "全体補正の途中の段階と、自動タグの結果を区別する" do
    options = { "proper_noun_correction" => true, "auto_tagging" => true }
    running = create_job!(options: options)
    review!(running, "running", stage_progress: { text: { complete: true } })
    refused = create_job!(options: options)
    review!(refused, "succeeded", stage_progress: { text: { complete: true }, stations: { skipped: "answer_unusable" } })
    audit!(refused, "completed", segment_count: 1, renamed_count: 1)
    tagged = create_job!(options: options)
    review!(tagged, "succeeded", stage_progress: { text: { complete: true }, stations: { decisions: [ { outcome: "replaced" }, { outcome: "kept" } ] } })
    audit!(tagged, "completed", segment_count: 1, renamed_count: 1, tagged_count: 2, rejected_tag_count: 0)
    get "#{JOBS}/#{running.id}"
    assert_equal %w[succeeded running waiting waiting waiting], stages(response.parsed_body["data"]).values_at("text_correction", "proper_nouns", "naming", "tagging", "apply")
    get "#{JOBS}/#{refused.id}"
    data = response.parsed_body["data"]
    assert_equal %w[failed answer_unusable], stage(data, "proper_nouns").values_at("status", "reason")
    assert_equal %w[unrecorded not_asked], stage(data, "tagging").values_at("status", "reason")
    get "#{JOBS}/#{tagged.id}"
    data = response.parsed_body["data"]
    assert_equal({ "decided" => 2, "replaced" => 1 }, stage(data, "proper_nouns")["counts"])
    assert_equal [ "succeeded", 2 ], [ stage(data, "tagging")["status"], stage(data, "tagging").dig("counts", "tagged_count") ]
  end

  test "開始時の指定が保存されていれば指定をそのまま、無ければ写しに残る分だけを返し、今の設定で補わない" do
    submission = AiAudioSubmission.create!(organization: @organization, organization_membership: @membership, submission_id: SecureRandom.uuid,
      processing_mode: "drive", started_at: Time.current, policy_snapshot: { "name" => "当時のポリシー", "cloud_correction" => true },
      requested_settings: { "settings" => { "scope" => "full", "mode" => "server", "model" => "auto", "folder_mode" => "ai" }, "organize" => true })
    saved = create_job!(options: { "folder_mode" => "ai" }, ai_audio_submission: submission, split_limits: { "audio_speed" => 1.5 })
    get "#{JOBS}/#{saved.id}"
    conditions = response.parsed_body.dig("data", "conditions")
    assert_equal [ "recorded", "full" ], [ conditions.dig("requested", "source"), conditions.dig("requested", "settings", "scope") ]
    assert_equal [ "当時のポリシー", 1.5 ], [ conditions.dig("system", "policy", "name"), conditions.dig("system", "split_limits", "audio_speed") ]

    snapshot = create_job!(options: { "folder_mode" => "original", "keep_names" => true })
    get "#{JOBS}/#{snapshot.id}"
    conditions = response.parsed_body.dig("data", "conditions")
    assert_equal "job_snapshot", conditions.dig("requested", "source")
    assert_equal({ "naming_only" => false, "keep_names" => true, "folder_mode" => "original" }, conditions.dig("requested", "settings"))
    assert_nil conditions.dig("system", "policy")

    legacy = create_job!(processing_options: nil)
    get "#{JOBS}/#{legacy.id}"
    conditions = response.parsed_body.dig("data", "conditions")
    assert_equal [ "none", nil, false, nil, nil ], [ conditions.dig("requested", "source"), conditions.dig("requested", "settings"),
      *conditions["system"].values_at("recorded", "split_limits", "proper_noun_correction") ]
  end

  test "文字起こしの比較は段階を分け、割り当てられなかった語を示し、閲覧を記録する" do
    job = create_job!
    segment = job.ai_audio_segments.first
    batch = batch!(job, state: "completed")
    request = request!([ batch ], outcome: "answered", response: { pieces: [], no_speech: false, provider_times: "provider" },
      unplaced: [ { "text" => "どちらか", "batch_ids" => [ batch.id ] } ])
    batch.update!(ai_audio_transcription_request: request)
    segment.ai_audio_analysis.update!(transcription: "投稿へ行く", text_model_transcription: "東京へ行く", summary: { corrected_transcription: "東京へ行く。", correction_status: "applied" })
    first = word!(job, batch, 1, "投稿", segment: segment)
    word!(job, batch, 2, "へ行く", segment: segment)
    word!(job, batch, 3, "境目", segment: nil)
    first.update!(group_leader_id: first.id, corrected_text: "東京")

    get "#{JOBS}/#{job.id}/transcripts"
    assert_response :ok
    row = response.parsed_body["data"].sole
    assert_equal [ "投稿へ行く", "東京へ行く", "東京へ行く。" ], row.values_at("assigned", "text_model", "corrected")
    assert_equal [ { "start_ms" => 0, "before" => "投稿", "after" => "東京" } ], row["changes"]
    unassigned = response.parsed_body["unassigned"]
    assert_equal [ 1, "境目", 1, "どちらか" ], [ unassigned["word_count"], unassigned.dig("words", 0, "text"), unassigned["unplaced_count"], unassigned.dig("unplaced", 0, "text") ]
    assert_equal job.id, OperationLog.find_by!(operation_type: "ai_job.transcripts_viewed").metadata["audio_job_id"]
    get "#{JOBS}/#{job.id}"
    assert_equal({ "assigned_words" => 2, "unassigned_words" => 1 }, stage(response.parsed_body["data"], "assignment")["counts"])
  end

  private

  def connection = ApplicationRecord.connection
  def ids = response.parsed_body["data"].map { it["id"] }
  def stages(data) = data["stages"].to_h { it.values_at("key", "status") }
  def stage(data, key) = data["stages"].find { it["key"] == key }

  def request_row(key)
    get "#{REQUESTS}/#{key}"
    response.parsed_body["data"]
  end

  def provider_call(status, gateway = SecureRandom.uuid, **result)
    { destination: "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.1-flash-lite:generateContent", sent_at: "2026-12-28T00:00:00.000Z",
      gateway_request_id: gateway, status: status, body: { contents: [ "送信本文" ] }, **result }
  end

  def record_answer!(batch, body)
    AiMaterials::TranscriptionRequests.record!({ "leases" => [ { "id" => batch.id, "lease_token" => "x" } ], "gateway_request_id" => SecureRandom.uuid,
      "model" => "gemini-transcribe-1", "request_ms" => 1000,
      "parts" => [ { "batch" => 0, "sent_start_ms" => 0, "sent_end_ms" => 900, "source_start_ms" => 0, "source_end_ms" => 900 } ],
      "response" => { "pieces" => [ { "text" => "東京" } ], "no_speech" => false, "provider_times" => "provider" },
      "answer_gzip" => [ ActiveSupport::Gzip.compress(body) ].pack("m0") }).fetch(:id)
  end

  # 実際の障害と同じ形：JSON としては正しく文章もあるが、提供元が incomplete と答え、同じ文が 1020 回続く。
  def unusable_request!
    job = create_job!(transcription_state: "failed", provider: "gemini_transcribe")
    batch = batch!(job, state: "failed")
    text = "発車します。" * 100 + REPEATED * 1020
    body = JSON.generate(status: "incomplete", steps: [ { type: "model_output", content: [ { type: "text", text: text } ] } ],
      usage: { total_input_tokens: 89_971, total_output_tokens: 31_965 })
    gateway = SecureRandom.uuid
    id = AiMaterials::TranscriptionRequests.record!({ "leases" => [ { "id" => batch.id, "lease_token" => "x" } ], "gateway_request_id" => gateway,
      "model" => "gemini-transcribe-1", "request_ms" => 3_598_769,
      "parts" => [ { "batch" => 0, "sent_start_ms" => 0, "sent_end_ms" => 900, "source_start_ms" => 100, "source_end_ms" => 1000 } ],
      "exchange" => { "provider_status" => 200, "gateway_status" => 422, "validation" => { "stage" => "schema", "issues" => [ { "path" => "status", "code" => "invalid_value" } ] } },
      "unusable" => { "provider_status" => 200, "failure_code" => "provider_incomplete_transcription", "body" => body } }).fetch(:id)
    batch.update!(ai_audio_transcription_request_id: id)
    audit!(job, "failed", operation: "transcription", batch_id: batch.id, gateway_request_id: gateway, model: "gemini-transcribe-1", failure_source: "gemini",
      failure_code: "provider_incomplete_transcription", failure_class: "provider_contract", provider_status: 200, gateway_status: 422)
    [ AiAudioTranscriptionRequest.find(id), job ]
  end

  def create_job!(options: {}, transcription_state: "succeeded", provider: "whisper", **attributes)
    source = drive_item!("元音声-#{SecureRandom.hex(4)}", "wav")
    folder = @organization.drive_items.create!(name: SecureRandom.hex(4), owner_user: @actor, item_type: :directory)
    options = { "transcription" => "cloud", "gemini" => true, "collection_pipeline" => "two_stage" }.merge(options)
    job = AiAudioJob.create!({ organization: @organization, organization_membership: @membership, source: source, output_folder: folder,
      submission_id: SecureRandom.uuid, state: "completed", processing_options: options, cloud_transcription_provider: provider }.merge(attributes))
    segment = job.ai_audio_segments.create!(drive_item: drive_item!("素材-#{SecureRandom.hex(4)}", "mp3", folder), position: 1, start_ms: 0, end_ms: 1000)
    transcribed = job.processing_options.nil? || job.processing_options["transcription"] != "none"
    segment.create_ai_audio_analysis!(transcription_state: transcription_state, transcription_method: "cloud", source_sha256: "b" * 64,
      transcription: ("本文" if transcription_state == "succeeded"), summary_state: "idle") if transcribed
    job
  end

  def drive_item!(name, extension, parent = nil)
    @organization.drive_items.create!(name: name, owner_user: @actor, item_type: :file, parent: parent, extension: extension,
      storage_key: "#{SecureRandom.uuid}.#{extension}", content_type: "audio/mpeg", file_hash: "b" * 64)
  end

  def batch!(job, state:)
    job.ai_audio_transcription_batches.create!(position: 1, state: state, duration_ms: 1000, available_at: Time.current, segment_ids: job.ai_audio_segments.ids,
      parts: [ { "start_ms" => 0, "end_ms" => 1000, "source_start_ms" => 0, "source_end_ms" => 1000 } ])
  end

  def request!(batches, **attributes)
    AiAudioTranscriptionRequest.create!(organization: @organization, batch_ids: batches.map(&:id), request_ms: 1000, model: "gemini-transcribe-1",
      gateway_request_id: SecureRandom.uuid, parts: [ { batch: 0, sent_start_ms: 0, sent_end_ms: 1000, source_start_ms: 0, source_end_ms: 1000 } ], **attributes)
  end

  def word!(job, batch, position, text, segment:)
    AiAudioTranscriptWord.create!(ai_audio_job_id: job.id, ai_audio_transcription_batch_id: batch.id, origin_ms: 0, position: position, text: text, timing: "timed",
      time_basis: "provider", start_ms: (position - 1) * 100, end_ms: position * 100, bound_start_ms: 0, bound_end_ms: 1000,
      ai_audio_segment_id: segment&.id, attribution: ("time" if segment))
  end

  def review!(job, state, error_code: nil, stage_progress: nil)
    connection.exec_insert("INSERT INTO ai_audio_collection_reviews (audio_job_id, state, error_code, stage_progress) VALUES ($1, $2, $3, $4::jsonb)",
      "test", [ job.id, state, error_code, stage_progress&.to_json ])
  end

  def audit!(job, event, operation: "collection_review", **details)
    AiAuditEvent.create!(organization: @organization, audio_job_id: job.id, event: event, operation: operation, details: details)
  end
end
