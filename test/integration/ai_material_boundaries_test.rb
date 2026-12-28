require "test_helper"
require "rack/test"

# 無音で切った候補を文字起こしの後に確かめ、確定した素材だけを元音声から作るまでの流れ。
# Go の代わりに内部 API を呼び、Go が受け取る値と、送った後の状態を確かめる。
class AiMaterialBoundariesTest < ActionDispatch::IntegrationTest
  MODEL = "gemini-decision-2".freeze

  setup do
    @actor = users(:one)
    @organization = organizations(:one)
    @membership = @actor.active_membership_for(@organization)
    configure_ai!(@organization, { "enabled" => true, "transcription" => "cloud", "gemini" => true }, provider: "gemini_transcribe")
    @saved_paths = []
    @source = create_audio!
    @batches = AiMaterials::BatchTranscription.new
  end

  teardown { @saved_paths.each { |path| FileUtils.rm_f(path) } }

  test "一文の途中の無音で切れた候補は、文字起こしの後に結合してから元音声の区間として素材を作る" do
    job = split!([ [ 0, 2_000 ], [ 3_500, 6_000 ], [ 9_000, 11_000 ] ])
    assert_equal [ "running", "transcribing", nil, "generating" ], job.values_at(:state, :material_phase, :lease_token, :split_stage)
    assert_equal [ @source.id ], job.ai_audio_segments.pluck(:drive_item_id).uniq
    assert_nil materials(:claim), "文字起こしが終わるまで素材を作らない"
    sent = job.ai_audio_transcription_batches.sole
    assert_equal 6_500 + 2 * AiMaterials::BatchTranscription::PAUSE_MS, sent.duration_ms

    transcribe!([ "まもなく2番線に", "電車がまいります。", "次は鶴橋です。" ])
    assert_empty AiAudioAnalysisUsage.where(operation: "summary"), "要約は素材が確定するまで予約しない"
    assert_nil AiMaterials::WorkerJobs.new.claim, "分割をやり直さない"
    lease = materials(:claim)
    # 規則だけで決まるので、モデルには尋ねない。
    assert_not lease.key?("boundaries")
    # 結合した区間は、間の無音（2000〜3500ms）を含む元音声の範囲。
    assert_equal [ [ 0, 6_000 ], [ 9_000, 11_000 ] ], lease["intervals"]
    assert_equal [ @source.absolute_storage_path.to_s, 0, 96 ], lease.values_at("source_path", "published_segments", "bitrate_kbps")
    assert_equal 200, publish(lease, "complete", lease["intervals"], offset: 0).status

    job.reload
    assert_equal [ "completed", "finalized", nil ], job.values_at(:state, :material_phase, :lease_token)
    first, second = job.ai_audio_segments.order(:position).to_a
    assert_equal [ [ 1, 0, 6_000 ], [ 2, 9_000, 11_000 ] ], [ first, second ].map { |segment| segment.values_at(:position, :start_ms, :end_ms) }
    assert_equal [ "まもなく2番線に電車がまいります。", "次は鶴橋です。" ], [ first, second ].map { |segment| segment.ai_audio_analysis.transcription }
    assert_equal [ [ 0, 2_000 ], [ 3_500, 6_000 ] ], first.recognition_ranges
    [ first, second ].each { |segment| assert_equal segment.drive_item.file_hash, segment.ai_audio_analysis.source_sha256 }
    assert_not_includes [ first, second ].map(&:drive_item_id), @source.id
    assert_equal [ first.id, second.id ], sent.reload.segment_ids
    assert_equal [ [ first.id, 2 ], [ second.id, 1 ] ], job.ai_audio_transcript_words.group(:ai_audio_segment_id).count.sort

    # 文字起こしの利用量は送った長さのまま。要約の予約は確定した素材の数だけ。
    usages = AiAudioAnalysisUsage.where(organization: @organization)
    assert_equal [ 6_500, %w[consumed] ], [ usages.where(operation: "transcription").sum(:audio_ms), usages.where(operation: "transcription").distinct.pluck(:state) ]
    assert_equal 2, usages.where(operation: "summary").count
    assert_equal 1, job.ai_audio_transcription_batches.count, "文字起こしは1回だけ"
    assert_equal sent.duration_ms, job.ai_audio_transcription_batches.sole.duration_ms
  end

  test "文字起こしに送る範囲と予約は、分割と同時に素材を作るときと変わらない" do
    intervals = [ [ 0, 2_000 ], [ 3_500, 6_000 ] ]
    deferred = split!(intervals)
    other = create_audio!
    old_worker = split!(intervals, source: other, deferred: false)
    assert_equal [ "completed", nil ], old_worker.values_at(:state, :material_phase)
    shape = ->(job) { job.ai_audio_transcription_batches.order(:position).map { |batch| [ batch.duration_ms, batch.parts, batch.segment_ids.size ] } }
    assert_equal shape.(old_worker), shape.(deferred)
    @batches.lease(limit: 10, per_owner: 10).each { |lease| @batches.permit(lease[:id], lease[:lease_token]) }
    charged = ->(job) { AiAudioAnalysisUsage.joins(ai_audio_analysis: :ai_audio_segment).where(ai_audio_segments: { ai_audio_job_id: job.id }).sum(:audio_ms) }
    assert_equal [ 4_500, 4_500 ], [ charged.(old_worker), charged.(deferred) ]
  end

  test "3つに切れた文の疑わしい境界は1回でまとめて尋ね、判断の経過を監査に残す" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 4_000 ], [ 5_000, 7_000 ], [ 8_000, 9_000 ] ])
    transcribe!([ "次は鶴橋。", "鶴橋。", "です。", "行きの電車。" ])
    lease = materials(:claim)
    assert_not lease.key?("intervals")
    asked = lease["boundaries"]
    assert_equal [ 1, 2, 3 ], asked.pluck("id").sort
    assert_equal 2, asked.first["id"], "続きに見える境界を先に尋ねる"
    question = asked.find { |boundary| boundary["id"] == 1 }
    # 無音の長さは、候補の前後に付けた余白（150ms）を除いた元音声の間。
    assert_equal [ "次は鶴橋。", "鶴橋。", 1_300, false, nil, "です。" ], question.values_at("left", "right", "silence_ms", "uncertain_times", "before", "after")

    request_id = SecureRandom.uuid
    answer = { "decisions" => [ decision(1, "merge", 0.92), decision(2, "merge", 0.97), decision(3, "merge", 0.55, "keep") ],
      "model" => MODEL, "gateway_request_id" => request_id, "provider_posts" => [ provider_post(request_id) ] }
    decided = materials("#{lease["id"]}/boundaries", lease, answer)
    assert_equal({ "intervals" => [ [ 0, 7_000 ], [ 8_000, 9_000 ] ], "published_segments" => 0 }, decided)
    # 応答が届かず呼び直しても、確定した区間は変わらない。
    assert_equal decided, materials("#{lease["id"]}/boundaries", lease, { "decisions" => [] })
    assert_equal "次は鶴橋。鶴橋。です。", job.ai_audio_segments.order(:position).first.ai_audio_analysis.transcription

    review = job.reload.boundary_review
    assert_equal [ [ 0, 2_000 ], [ 3_000, 4_000 ], [ 5_000, 7_000 ], [ 8_000, 9_000 ] ], review["candidates"]
    assert_equal [ %w[merge model_merge model], %w[merge model_merge model], %w[keep model_unsure model] ],
      review["boundaries"].map { |boundary| boundary.values_at("result", "final_reason", "decided_by") }
    event = AiAuditEvent.where(audio_job_id: job.id, operation: "material_boundary", event: "completed").sole
    assert_equal [ 4, 2, 2, 3, request_id ], event.details.values_at("candidate_count", "segment_count", "merged_count", "asked", "gateway_request_id")
    assert_not_includes event.details.to_json, "鶴橋", "話した内容は監査の一覧に出さない"
    call = AiMaterials::Tracing::RequestIndex.for_job(job.id).find { |row| row["operation"] == "material_boundary" }
    assert_equal [ request_id, "answered" ], call.values_at("gateway_request_id", "verdict")
    assert_equal [ "saved", MODEL ], AiMaterials::Tracing::RequestReport.new([ call ]).list.sole.then { |row| [ row.dig(:statuses, :adoption), row[:model] ] }
  end

  test "意思決定モデルが失敗しても、候補のまま素材を作る" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 4_000 ] ])
    transcribe!([ "次は鶴橋。", "鶴橋です。" ])
    lease = materials(:claim)
    decided = materials("#{lease["id"]}/boundaries", lease, { "failure" => { "failure_source" => "gateway", "failure_code" => "quota_rpd" } })
    assert_equal [ [ 0, 2_000 ], [ 3_000, 4_000 ] ], decided["intervals"]
    assert_equal 200, publish(lease, "complete", decided["intervals"], offset: 0).status
    assert_equal "completed", job.reload.state
    assert_equal [ "quota_rpd", "keep", "model_failed" ],
      [ job.boundary_review.dig("decision", "failure_code"), *job.boundary_review["boundaries"].sole.values_at("result", "final_reason") ]
    assert_equal 2, SummaryCount.of(job)
  end

  test "形の合わない答え・答えの無い境界は維持する" do
    split!([ [ 0, 2_000 ], [ 3_000, 4_000 ] ])
    transcribe!([ "次は鶴橋。", "鶴橋です。" ])
    lease = materials(:claim)
    [ { "id" => 1, "choice" => "keep", "outcome" => "merge", "probability" => 1 }, { "id" => 9, "choice" => "merge", "outcome" => "merge", "probability" => 1 }, "merge" ]
      .then { |decisions| assert_equal 2, materials("#{lease["id"]}/boundaries", lease, { "decisions" => decisions })["intervals"].size }
  end

  test "一部の文字起こしに失敗したら、その境界を維持して素材を作り、後の再試行は確定した素材に入る" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 4_000 ], [ 5_000, 6_000 ] ], maximum_batch_ms: 3_500)
    first, second = job.ai_audio_transcription_batches.order(:position).to_a
    assert_equal 2, first.segment_ids.size
    lease = @batches.claim
    @batches.complete(lease[:id], lease[:lease_token], result(lease, [ "まもなく2番線に", "電車が" ]))
    failed = @batches.claim
    assert_equal second.id, failed[:id]
    @batches.fail(failed[:id], failed[:lease_token], { "reason" => "gateway_http_error", "retryable" => true })

    work = materials(:claim)
    assert_equal [ [ 0, 4_000 ], [ 5_000, 6_000 ] ], work["intervals"]
    assert_equal "transcription_unavailable", job.reload.boundary_review["boundaries"].last["final_reason"]
    assert_equal 200, publish(work, "complete", work["intervals"], offset: 0).status
    assert_equal %w[succeeded failed], job.ai_audio_segments.order(:position).map { |segment| segment.ai_audio_analysis.transcription_state }

    assert @batches.retry(job.reload)
    lease = @batches.claim
    @batches.complete(lease[:id], lease[:lease_token], result(lease, [ "まいります。" ]))
    assert_equal %w[succeeded succeeded], job.ai_audio_segments.reload.order(:position).map { |segment| segment.ai_audio_analysis.reload.transcription_state }
    assert_equal 2, job.ai_audio_segments.count
    assert_nil materials(:claim), "確定した素材は作り直さない"
  end

  test "文字起こしが欠けた境界は維持し、時刻のずれた境界は規則だけで結合しない" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 6_000 ], [ 7_000, 8_000 ] ])
    lease = @batches.claim
    answer = result(lease, [ "まもなく2番線に", "電車は", "まいります。" ])
    # 1語目の終わりが次の候補に入り、2つ目と3つ目の間は文字起こしが欠けている。
    answer["words"][0].merge!("end_ms" => 3_100, "bound_end_ms" => 3_100)
    answer["recovery"] = { "status" => "partial", "reasons" => [ "provider_incomplete" ], "missing" => [ { "start_ms" => 5_800, "end_ms" => 6_000 } ], "gaps" => [] }
    @batches.complete(lease[:id], lease[:lease_token], answer)
    work = materials(:claim)
    assert_equal [ [ 1, true ] ], work["boundaries"].map { |boundary| boundary.values_at("id", "uncertain_times") }
    assert_equal [ %w[ask dependent_tail_uncertain], %w[keep transcript_missing] ],
      job.reload.boundary_review["boundaries"].map { |boundary| boundary.values_at("rule", "reason") }
  end

  test "候補の境界をまたいで素材を決められなかった語は、結合した素材の語になる" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 4_000 ] ])
    lease = @batches.claim
    answer = result(lease, [ "まもなく2番線に", "電車がまいります。" ])
    answer["words"].insert(1, { "text" => "、", "timing" => "untimed", "bound_start_ms" => 500, "bound_end_ms" => 3_100 })
    answer["words"].each_with_index { |word, index| word["index"] = index }
    @batches.complete(lease[:id], lease[:lease_token], answer)
    assert_equal 1, job.ai_audio_transcript_words.where(ai_audio_segment_id: nil).count
    work = materials(:claim)
    materials("#{work["id"]}/boundaries", work, { "decisions" => [ decision(1, "merge", 0.9) ] })
    segment = job.ai_audio_segments.sole
    assert_equal [ segment.id ], job.ai_audio_transcript_words.distinct.pluck(:ai_audio_segment_id)
    assert_equal "まもなく2番線に、電車がまいります。", segment.ai_audio_analysis.transcription
  end

  test "素材を作る途中で止まっても、確定した区間の続きから再開し、同じ素材を二重に作らない" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 4_000 ], [ 5_000, 6_000 ] ])
    transcribe!([ "次は鶴橋です。", "次は今里。", "今里です。" ])
    lease = materials(:claim)
    intervals = materials("#{lease["id"]}/boundaries", lease, { "decisions" => [ decision(2, "keep", 0.9) ] })["intervals"]
    assert_equal 200, publish(lease, "segments", intervals.first(1), offset: 0).status
    # 応答が届かず同じ部分を送り直しても、登録済みの素材は増えない。
    assert_equal 422, publish(lease, "segments", intervals.first(1), offset: 0).status
    assert_equal 422, publish(lease, "complete", [ [ 3_000, 4_500 ] ], offset: 1).status
    assert_equal 422, publish(lease, "complete", intervals[1, 1], offset: 1).status, "一部を残したまま終えない"
    made = job.ai_audio_segments.order(:position).first.drive_item_id

    travel 20.minutes do
      assert_nil AiMaterials::WorkerJobs.new.claim
      assert_equal [ "failed", "worker_timeout" ], job.reload.values_at(:state, :error_code)
      assert_equal 409, publish(lease, "complete", intervals.drop(1), offset: 1).status
      sign_in_with_magic_link(@actor)
      post "/api/v1/organizations/#{@organization.id}/ai_audio_jobs/#{job.id}/retry_split"
      assert_response :accepted
      assert_nil AiMaterials::WorkerJobs.new.claim, "分割からはやり直さない"
      resumed = materials(:claim)
      assert_not resumed.key?("boundaries"), "モデルに尋ね直さない"
      assert_equal [ intervals, 1 ], resumed.values_at("intervals", "published_segments")
      assert_equal 200, publish(resumed, "complete", intervals.drop(1), offset: 1).status
    end
    assert_equal "completed", job.reload.state
    assert_equal made, job.ai_audio_segments.order(:position).first.drive_item_id
    assert_equal 3, @organization.drive_items.where(extension: "mp3").count
  end

  test "候補を分けて受け取る途中で失敗した分割は、候補の続きから再開する" do
    lease = start!
    assert_equal 200, post_split(lease, "segments", [ [ 0, 1_000 ] ], offset: 0, deferred: true).status
    assert_equal 422, post_split(lease, "complete", [ [ 2_000, 3_000 ] ], offset: 1, deferred: false).status, "候補とファイルを混ぜない"
    AiMaterials::WorkerJobs.new.fail(job_id: lease[:id], token: lease[:lease_token])
    job = AiAudioJob.find(lease[:id])
    job.update!(state: "queued", error_code: nil)
    lease = with_review("0") { AiMaterials::WorkerJobs.new.claim }
    assert_equal [ 1, 1_000, true ], [ *lease.values_at(:published_segments, :published_until_ms), lease.dig(:split_options, "defer_materials") ]
    assert_equal 200, post_split(lease, "complete", [ [ 2_000, 3_000 ] ], offset: 1, deferred: true).status
    assert_equal [ "transcribing", 2 ], [ job.reload.material_phase, job.ai_audio_segments.count ]
  end

  test "素材を待つ間は、元音声を素材として見せず、処理待ちの件数にも数えない" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 4_000 ] ])
    assert_equal 0, AiMaterials::SubmissionMaterials.count_for(job)
    assert_empty AiAudioSegment.materialized.where(ai_audio_job_id: job.id)
    assert_not AiAudioJob.preparing.exists?(job.id)
    assert_equal "processing", AiMaterials::Tracing::JobIndex.rows(AiAudioJob.where(id: job.id)).sole[:outcome]
    status = job.status_json
    assert_equal [ "running", "generating", "transcribing", 2, 0 ], status.values_at(:state, :split_stage, :material_phase, :generated_count, :transcribed_count)
    sign_in_with_magic_link(@actor)
    get "/api/v1/organizations/#{@organization.id}/ai_audio_jobs/#{job.id}/analyses"
    assert_response :not_found
  end

  test "利用枠の回復待ちを取り消すと、候補のまま素材を作る" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 4_000 ] ])
    lease = @batches.claim
    @batches.fail(lease[:id], lease[:lease_token], { "quota" => true, "reason" => "quota_rpd", "retry_at" => 5.hours.from_now.iso8601 })
    assert_nil materials(:claim)
    assert_equal [ "transcription" ], AiMaterials::QuotaWaitCancel.call(job, actor: @actor, via: "uploader")
    assert_equal [ [ 0, 2_000 ], [ 3_000, 4_000 ] ], materials(:claim)["intervals"]
  end

  test "元音声が文字起こしの後に差し替えられていたら、素材を作らずに理由を残す" do
    job = split!([ [ 0, 2_000 ] ])
    transcribe!([ "次は鶴橋です。" ])
    @source.update!(file_hash: "c" * 64)
    assert_nil materials(:claim)
    assert_equal [ "failed", "source_unavailable", "finalizing" ], job.reload.values_at(:state, :error_code, :material_phase)
  end

  test "文字起こしなし・命名のみ・Whisper・設定で止めたときは、これまでどおり分割と同時に素材を作る" do
    options = ->(settings) { start!(source: create_audio!, settings: settings).fetch(:split_options) }
    assert options.({ scope: "transcription", mode: "server", model: "auto" })["defer_materials"]
    assert_not options.({ scope: "split" }).key?("defer_materials")
    assert_not options.({ scope: "transcription", mode: "server", model: "auto", naming_only: true }).key?("defer_materials")
    assert_not with_review("0") { options.({ scope: "transcription", mode: "server", model: "auto" }) }.key?("defer_materials")
    configure_ai!(@organization, { "enabled" => true, "transcription" => "cloud", "gemini" => true }, provider: "whisper")
    lease = start!(source: create_audio!, settings: { scope: "transcription", mode: "server", model: "auto" })
    assert_not lease[:split_options].key?("defer_materials")
    assert_equal 422, post_split(lease, "complete", [ [ 0, 1_000 ] ], offset: 0, deferred: true).status, "求めていない候補は受け付けない"
  end

  test "発話の無い録音は、文字起こしも素材も待たずに終える" do
    job = split!([])
    assert_equal [ "completed", nil, 0 ], [ *job.values_at(:state, :material_phase), job.ai_audio_segments.count ]
  end

  test "システム管理者は判断の経過を読め、境界の本文は閲覧を記録する応答だけに含める" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 4_000 ] ])
    transcribe!([ "まもなく2番線に", "電車がまいります。" ])
    work = materials(:claim)
    publish(work, "complete", work["intervals"], offset: 0)
    trace = AiMaterials::Tracing::JobTrace.new(job.reload).to_h
    boundaries = trace.fetch(:material_boundaries)
    assert_equal [ "finalized", [ [ 0, 2_000 ], [ 3_000, 4_000 ] ], [ [ 0, 4_000 ] ] ], boundaries.values_at(:phase, :candidates, :segments)
    assert_equal [ "merge", "dependent_tail", "rule" ], boundaries[:boundaries].sole.values_at("result", "final_reason", "decided_by")
    assert_not_includes trace.to_json, "2番線"
    assert_equal [ 1, 4_000 ], trace[:audio].values_at("material_count", "material_ms")
    assert_equal "succeeded", trace[:stages].find { |stage| stage[:key] == "split" }[:status]
    page = AiMaterials::Tracing::JobTranscripts.new(job).page(1)
    assert_equal [ "まもなく2番線に", "電車がまいります。" ], page[:material_boundaries].sole.values_at("left", "right")
  end

  private

  module SummaryCount
    def self.of(job)
      AiAudioAnalysisUsage.joins(ai_audio_analysis: :ai_audio_segment).where(operation: "summary", ai_audio_segments: { ai_audio_job_id: job.id }).count
    end
  end

  def with_review(value)
    previous = ENV["MITSUBACHI_AI_BOUNDARY_REVIEW"]
    ENV["MITSUBACHI_AI_BOUNDARY_REVIEW"] = value
    yield
  ensure
    ENV["MITSUBACHI_AI_BOUNDARY_REVIEW"] = previous
  end

  def decision(id, choice, probability, outcome = choice)
    { "id" => id, "choice" => choice, "outcome" => outcome, "probability" => probability }
  end

  def provider_post(request_id)
    { "destination" => "https://generativelanguage.googleapis.com/v1beta/decisions", "sent_at" => Time.current.iso8601,
      "gateway_request_id" => request_id, "status" => 200, "verdict" => "answered", "body" => { "input" => "次は鶴橋。" }, "response" => "{}" }
  end

  def start!(source: @source, settings: nil)
    input = { "source_ids" => [ source.id ], "submission_id" => SecureRandom.uuid, "organize" => true }
    input["settings"] = settings.deep_stringify_keys if settings
    AiMaterials::StartSubmission.new(user: @actor, membership: @membership, organization: @organization, mode: "drive", input: input).call
    AiMaterials::WorkerJobs.new.claim
  end

  def split!(intervals, source: @source, deferred: true, maximum_batch_ms: AiMaterials::BatchTranscription::MAXIMUM_MS)
    lease = start!(source: source)
    assert lease.dig(:split_options, "defer_materials")
    response = post_split(lease, "complete", intervals, offset: 0, deferred: deferred, batches: plan(intervals, maximum_batch_ms))
    assert_equal 200, response.status, response.body
    AiAudioJob.find(lease[:id])
  end

  # Go の計画と同じく、離れた範囲の間に PAUSE_MS を入れて並べる。
  def plan(intervals, maximum)
    pause = AiMaterials::BatchTranscription::PAUSE_MS
    intervals.each_with_object([]) do |(from, to), batches|
      batch = batches.last
      if batch.nil? || batch["duration_ms"] + pause + to - from > maximum
        batches << (batch = { "duration_ms" => 0, "parts" => [] })
      end
      start = batch["parts"].any? ? batch["duration_ms"] + pause : 0
      batch["duration_ms"] = start + to - from
      batch["parts"] << { "start_ms" => start, "end_ms" => batch["duration_ms"], "source_start_ms" => from, "source_end_ms" => to }
    end
  end

  def transcribe!(texts)
    lease = @batches.claim
    @batches.permit(lease[:id], lease[:lease_token])
    @batches.complete(lease[:id], lease[:lease_token], result(lease, texts))
  end

  # 範囲ごとに1語が、始まりの100msから400msあるもの。
  def result(lease, texts)
    parts = lease[:parts]
    words = parts.zip(texts).each_with_index.map do |(part, text), index|
      start = part["source_start_ms"] + 100
      { "index" => index, "text" => text, "timing" => "timed", "start_ms" => start, "end_ms" => start + 400, "bound_start_ms" => start, "bound_end_ms" => start + 400 }
    end
    timeline = parts.map { |part| { "sent_start_ms" => part["start_ms"], "sent_end_ms" => part["end_ms"], **part.slice("source_start_ms", "source_end_ms") } }
    { "words" => words, "timeline" => timeline, "request_ms" => parts.last["end_ms"], "provider_times" => "provider", "model" => "gemini-transcribe-1" }
  end

  def internal
    @internal ||= Rack::Test::Session.new(Rack::MockSession.new(Rack::Builder.parse_file(Rails.root.join("config/ai_internal.ru").to_s).then { |app| Array(app).first }))
  end

  def materials(path, lease = nil, body = nil)
    internal.header("X-AI-Lease", lease && lease["lease_token"])
    internal.post("/internal/ai/v1/audio_materials/#{path}", body&.to_json, { "CONTENT_TYPE" => "application/json" })
    assert_equal 200, internal.last_response.status, internal.last_response.body
    JSON.parse(internal.last_response.body)["data"]
  end

  def post_split(lease, action, intervals, offset:, deferred:, batches: nil)
    body = { intervals: intervals.to_json, offset: offset.to_s, recognition: intervals.map { |from, to| [ [ 0, to - from ] ] }.to_json }
    deferred ? body[:deferred] = "true" : body[:files] = intervals.map { mp3 }
    body[:transcription_batches] = (batches || plan(AiAudioJob.find(lease[:id]).ai_audio_segments.pluck(:start_ms, :end_ms) + intervals, 3_000_000)).to_json if action == "complete"
    send_files("audio_jobs", lease[:id], lease[:lease_token], action, body)
  end

  def publish(lease, action, intervals, offset:)
    send_files("audio_materials", lease["id"], lease["lease_token"], action,
      { intervals: intervals.to_json, offset: offset.to_s, files: intervals.map { mp3 }, metrics: { encode_ms: 12 }.to_json })
  end

  def send_files(kind, id, token, action, body)
    internal.header("X-AI-Lease", token)
    internal.post("/internal/ai/v1/#{kind}/#{id}/#{action}", body)
    AiAudioSegment.where(ai_audio_job_id: id).where.not(drive_item_id: @source.id).includes(:drive_item).each { |segment| @saved_paths << segment.drive_item.absolute_storage_path }
    internal.last_response
  end

  def mp3
    file = Tempfile.new([ "segment", ".mp3" ], binmode: true)
    file.write("ID3\x03\x00\x00\x00\x00\x00\x00".b)
    file.flush
    Rack::Test::UploadedFile.new(file.path, "audio/mpeg")
  end

  def create_audio!
    samples = SecureRandom.bytes(160)
    content = "RIFF".b + [ 36 + samples.bytesize ].pack("V") + "WAVEfmt ".b + [ 16, 1, 1, 8000, 16000, 2, 16 ].pack("VvvVVvv") + "data".b + [ samples.bytesize ].pack("V") + samples
    file = @organization.drive_items.create!(name: SecureRandom.hex(8), owner_user: @actor, item_type: :file, extension: "wav",
      storage_key: "#{SecureRandom.uuid}.wav", content_type: "audio/wav", file_hash: Digest::SHA256.hexdigest(content))
    FileUtils.mkdir_p(file.absolute_storage_path.dirname)
    file.absolute_storage_path.binwrite(content)
    @saved_paths << file.absolute_storage_path
    file
  end
end
