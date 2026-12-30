require "test_helper"
require "rack/test"

# 無音で切った候補を、全体補正の答えで結合し、確定した素材だけを元音声から作るまでの流れ。
# Go の代わりに内部 API を呼び、Go が受け取る値と、送った後の状態を確かめる。
class AiMaterialBoundariesTest < ActionDispatch::IntegrationTest
  TOKEN = "d" * 64

  setup do
    # Go の migration と同じ契約の、全体補正の表と関数。
    connection.execute(<<~SQL)
      CREATE TABLE ai_audio_collection_reviews (audio_job_id bigint PRIMARY KEY, state text NOT NULL DEFAULT 'waiting',
        lease_token text, lease_expires_at timestamptz, input jsonb, result jsonb, error_code text,
        created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now(),
        next_attempt_at timestamptz, retry_count integer NOT NULL DEFAULT 0, stage_progress jsonb);
      CREATE FUNCTION enqueue_ai_audio_collection_review(job_id bigint) RETURNS boolean LANGUAGE sql AS $$
        WITH added AS (INSERT INTO ai_audio_collection_reviews (audio_job_id) VALUES (job_id) ON CONFLICT DO NOTHING RETURNING 1)
        SELECT EXISTS (SELECT 1 FROM added);
      $$;
      CREATE FUNCTION finish_ai_audio_collection_apply(job_id bigint, token text) RETURNS boolean LANGUAGE sql AS $$
        WITH changed AS (UPDATE ai_audio_collection_reviews SET state = 'succeeded', lease_token = NULL, lease_expires_at = NULL
          WHERE audio_job_id = job_id AND state = 'applying' AND lease_token = token RETURNING 1)
        SELECT EXISTS (SELECT 1 FROM changed);
      $$;
    SQL
    @actor = users(:one)
    @organization = organizations(:one)
    @membership = @actor.active_membership_for(@organization)
    configure_ai!(@organization, { "enabled" => true, "transcription" => "cloud", "gemini" => true }, provider: "gemini_transcribe")
    @saved_paths = []
    @source = create_audio!
    @batches = AiMaterials::BatchTranscription.new
  end

  teardown { @saved_paths.each { |path| FileUtils.rm_f(path) } }

  test "一続きと答えた候補だけを結合し、間の無音を含む元音声の区間として、補正の後に素材を作る" do
    job = split!([ [ 0, 2_000 ], [ 3_500, 6_000 ], [ 9_000, 11_000 ] ])
    assert_equal [ "running", "transcribing", nil, "generating" ], job.values_at(:state, :material_phase, :lease_token, :split_stage)
    assert_equal [ @source.id ], job.ai_audio_segments.pluck(:drive_item_id).uniq
    sent = job.ai_audio_transcription_batches.sole
    assert_equal 6_500 + 2 * AiMaterials::BatchTranscription::PAUSE_MS, sent.duration_ms

    transcribe!([ "まもなく2番線に", "電車がまいります。", "次は鶴橋です。" ])
    assert_nil materials(:claim), "全体補正の答えを待つ"
    assert_nil AiMaterials::WorkerJobs.new.claim, "分割をやり直さない"

    input = read_review!(job)
    assert_equal [ [ nil, nil ], [ true, 1_500 ], [ true, 3_000 ] ], input["items"].map { |item| item.values_at("may_continue", "silence_ms") }
    assert_equal %w[segment_001.mp3 segment_002.mp3 segment_003.mp3], input["items"].pluck("filename")
    assert(input["items"].none? { |item| item.key?("units") }, "本文と同じ語を番号付きで重ねて送らない")
    first, second, third = input["items"].pluck("id")
    apply_review!(job, input, [
      edit(first, title: "2番線", summary: "前半", keywords: %w[2番線], entities: %w[2番線]),
      edit(second, title: "電車", summary: "後半", text: "列車がまいります。", changes: [ { before: "電車", after: "列車", reason: "表記" } ],
        sentences: %w[列車がまいります。], starts_sentence: false,
        keywords: %w[列車 2番線], continues_previous: true, joined_title: "2番線到着", joined_summary: "2番線に列車が来る案内"),
      edit(third, title: "次の駅", continues_previous: false, sentences: %w[次は鶴橋です。], starts_sentence: true)
    ])

    lease = materials(:claim)
    # 結合した区間は、間の無音（2000〜3500ms）を含む元音声の範囲。
    assert_equal [ [ 0, 6_000 ], [ 9_000, 11_000 ] ], lease["intervals"]
    assert_equal [ @source.absolute_storage_path.to_s, 0, 96 ], lease.values_at("source_path", "published_segments", "bitrate_kbps")
    assert_equal 200, publish(lease, "complete", lease["intervals"], offset: 0).status

    job.reload
    assert_equal [ "completed", "finalized", nil ], job.values_at(:state, :material_phase, :lease_token)
    joined, apart = job.ai_audio_segments.order(:position).to_a
    assert_equal [ [ first, 1, 0, 6_000 ], [ third, 2, 9_000, 11_000 ] ], [ joined, apart ].map { |segment| segment.values_at(:id, :position, :start_ms, :end_ms) }
    assert_equal %w[001-2番線到着 002-次の駅], [ joined, apart ].map { |segment| segment.drive_item.name }
    assert_equal [ [ 0, 2_000 ], [ 3_500, 6_000 ] ], joined.recognition_ranges
    [ joined, apart ].each { |segment| assert_equal segment.drive_item.file_hash, segment.ai_audio_analysis.source_sha256 }

    # 本文・補正・要約・用語は、結合した素材全体のものになる。
    analysis = joined.ai_audio_analysis
    assert_equal "まもなく2番線に電車がまいります。", analysis.transcription
    assert_equal [ "2番線に列車が来る案内", "まもなく2番線に列車がまいります。", "2番線到着", %w[2番線 列車], "applied" ],
      analysis.summary.values_at("summary", "corrected_transcription", "filename_title", "keywords", "correction_status")
    assert_equal({ first => "まもなく2番線に列車がまいります。", third => nil }, AiMaterials::CollectionReview.final_texts(job.id).slice(first, third))
    # 語とその時刻はそのまま残り、文は結合した素材の中でつながる。
    words = job.ai_audio_transcript_words.where(ai_audio_segment_id: first).order(:origin_ms).to_a
    assert_equal [ [ 100, nil ], [ 3_600, "列車がまいります。" ] ], words.map { |word| [ word.start_ms, word.corrected_text ] }
    assert_equal [ "まもなく2番線に列車がまいります。", "次は鶴橋です。" ], AiMaterials::CurrentSentences.for(job).map(&:current_text)

    # 文字起こしも利用量の記録も増えない。
    assert_equal [ first, third ], sent.reload.segment_ids
    assert_equal [ sent.id ], job.ai_audio_transcription_batches.ids
    usages = AiAudioAnalysisUsage.where(organization: @organization)
    assert_equal [ 6_500, 3 ], [ usages.where(operation: "transcription").sum(:audio_ms), usages.where(operation: "summary").sum(:request_count) ]
    assert_equal %w[consumed], usages.distinct.pluck(:state)

    review = job.boundary_review
    assert_equal [ %w[merge continues], %w[keep separate] ], review["boundaries"].map { |boundary| boundary.values_at("result", "reason") }
    assert_equal({ first.to_s => [ first, second ] }, review["members"])
    event = AiAuditEvent.where(audio_job_id: job.id, operation: "material_boundary", event: "completed").sole
    assert_equal [ "collection_review", 3, 2, 1, 2 ], event.details.values_at("decided_by", "candidate_count", "segment_count", "merged_count", "asked")
    assert_not_includes event.details.to_json, "番線", "話した内容は監査の一覧に出さない"
  end

  # 本番のジョブ408の時刻（元音声の時刻は820秒を引いたもの）。「で」は挟んだ無音（136190〜136440）の中、「す。」は次の範囲の
  # 中で始まる。語の間隔はどれも約0.224秒で、無音をまたいで等間隔に付いている。
  SEAM = [ [ "次は", 135_260, 1_848 ], [ "来", 135_484, 2_072 ], [ "日、", 135_707, 2_295 ], [ "来", 135_931, 2_519 ], [ "日", 136_155, 2_743 ],
    [ "で", 136_378, 71_072 ], [ "す。", 136_602, 71_234 ], [ "お", 136_825, 71_457 ], [ "客", 137_049, 71_681 ], [ "様に。", 137_272, 71_904 ] ].freeze
  SEAM_TIMELINE = [ { "sent_start_ms" => 133_412, "sent_end_ms" => 136_190, "source_start_ms" => 0, "source_end_ms" => 2_778 },
    { "sent_start_ms" => 136_440, "sent_end_ms" => 138_440, "source_start_ms" => 71_072, "source_end_ms" => 73_072 } ].freeze

  def transcribe_seam!(words: SEAM, timeline: SEAM_TIMELINE)
    lease = @batches.claim
    @batches.permit(lease[:id], lease[:lease_token])
    given = words.each_with_index.map do |(text, sent, source), index|
      { "index" => index, "text" => text, "provider_start_ms" => sent, "provider_end_ms" => sent + 224, "timing" => "timed",
        "start_ms" => source, "end_ms" => source + 30, "bound_start_ms" => source, "bound_end_ms" => source + 30 }
    end
    @batches.complete(lease[:id], lease[:lease_token], { "words" => given, "timeline" => timeline, "request_ms" => 140_000, "provider_times" => "provider", "model" => "gemini-transcribe-1" })
  end

  test "無音の中で始まる語のある境目だけを尋ね、答えた語数を前の素材へ移して、ありうる範囲を付け直す" do
    job = split!([ [ 0, 2_900 ], [ 71_000, 73_100 ] ])
    transcribe_seam!
    given = -> { job.ai_audio_transcript_words.order(:origin_ms, :position).pluck(:id, :text, :provider_start_ms, :provider_end_ms) }
    before = given.call
    input = read_review!(job)
    first, second = input["items"]
    assert_equal [ [ "次は来日、来日", nil ], [ "です。お客様に。", true ] ], [ first, second ].map { |item| item.values_at("raw", "boundary_uncertain") }
    assert_equal [ %w[次は 来 日、 来 日], %w[で す。 お 客 様に。] ], [ first, second ].pluck("words")

    # 「で」だけでなく、次の範囲の中で始まる「す。」も移る。補正は、移した後の本文についてのもの。
    apply_review!(job, input, [
      edit(first["id"], title: "来日", text: "次は来日、来日でございます。", changes: [ { before: "です。", after: "でございます。", reason: "表記" } ], sentences: %w[次は来日、来日でございます。]),
      edit(second["id"], title: "お願い", moved_words: 2, sentences: %w[お客様に。], starts_sentence: true) ])
    assert_equal before, given.call, "語・順序・提供元の時刻は変わらない"
    left, right = job.ai_audio_segments.order(:position).to_a
    assert_equal %w[次は来日、来日です。 お客様に。], [ left, right ].map { |segment| segment.ai_audio_analysis.transcription }
    assert_equal "次は来日、来日でございます。", left.ai_audio_analysis.summary["corrected_transcription"]
    moved = job.ai_audio_transcript_words.where(text: %w[で す。]).order(:position).to_a
    assert_equal [ [ left.id, "bounds", "outside", nil, nil, 2_743, 2_900 ] ] * 2,
      moved.map { |word| word.values_at(:ai_audio_segment_id, :attribution, :timing, :start_ms, :end_ms, :bound_start_ms, :bound_end_ms) }
    assert_equal [ [ "次は来日、来日でございます。", 1_848, 2_900, false ], [ "お客様に。", 71_457, 71_934, true ] ],
      job.ai_audio_transcript_sentences.order(:position).pluck(:text, :start_ms, :end_ms, :precise)
  end

  test "前の素材の末尾の語も後ろへ移せ、移さない答えでは語も時刻も変えない" do
    [ [ -2, [ "次は来日、", "来日です。お客様に。" ], [ 71_000, 71_102 ] ], [ 0, [ "次は来日、来日", "です。お客様に。" ], nil ], [ nil, [ "次は来日、来日", "です。お客様に。" ], nil ] ].each do |moved, texts, range|
      job = split!([ [ 0, 2_900 ], [ 71_000, 73_100 ] ], source: create_audio!)
      transcribe_seam!
      input = read_review!(job)
      ids = input["items"].pluck("id")
      apply_review!(job, input, [ edit(ids[0]), edit(ids[1], **(moved.nil? ? {} : { moved_words: moved })) ])
      segments = job.ai_audio_segments.order(:position).to_a
      assert_equal texts, segments.map { |segment| segment.ai_audio_analysis.transcription }
      words = job.ai_audio_transcript_words.order(:origin_ms, :position).to_a
      assert_equal (range ? 2 : 0), words.count { |word| word.timing == "outside" }
      assert_equal [ range ] * 2, words.select { |word| word.timing == "outside" }.map { |word| [ word.bound_start_ms, word.bound_end_ms ] } if range
      assert_equal SEAM.map(&:first), words.map(&:text)
      review_state!(job, state: "succeeded")
    end
  end

  test "無音の中で始まる語が無い境目と、1つの素材の中の無音は尋ねない" do
    job = split!([ [ 0, 2_900 ], [ 71_000, 73_100 ] ])
    transcribe_seam!(words: SEAM.reject { |text, _, _| text == "で" })
    assert_equal [ nil, nil ], read_review!(job)["items"].pluck("boundary_uncertain")
    assert(read_review!(job)["items"].none? { |item| item.key?("words") })
  end

  test "文の途中で切れた素材は、素材を分けたままでも、続きだという答えで1つの文になる" do
    # 句点では、どちらの境目も同じに見える。切れ目が文の途中かどうかは starts_sentence だけが表す。
    job = split!([ [ 0, 2_000 ], [ 3_000, 5_000 ], [ 6_000, 8_000 ] ])
    review!(job, %w[お乗り換えの方は 2番線です 次は鶴橋です]) do |ids|
      [ edit(ids[0], sentences: %w[お乗り換えの方は]), edit(ids[1], continues_previous: false, sentences: %w[2番線です。], starts_sentence: false),
        edit(ids[2], continues_previous: false, sentences: %w[次は鶴橋です。], starts_sentence: true) ]
    end
    assert_equal 3, job.ai_audio_segments.count
    assert_equal [ [ "お乗り換えの方は2番線です", 100, 3_500 ], [ "次は鶴橋です", 6_100, 6_500 ] ],
      job.ai_audio_transcript_sentences.order(:position).pluck(:text, :start_ms, :end_ms)
  end

  test "本文と一致せず Go が文を捨てた素材は、補正と名前だけを反映し、句読点で区切る" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 5_000 ] ])
    segments = review!(job, %w[電車がまいります。 次は鶴橋です。]) do |ids|
      [ edit(ids[0], title: "到着", text: "列車がまいります。", changes: [ { before: "電車", after: "列車", reason: "表記" } ]), edit(ids[1], title: "次の駅", continues_previous: false) ]
    end
    assert_equal %w[001-到着 002-次の駅], segments.map { |segment| segment.drive_item.name }
    assert_equal [ [ "列車がまいります。", "first" ], [ "次は鶴橋です。", "punctuation" ] ], job.ai_audio_transcript_sentences.order(:position).pluck(:text, :start_basis)
    assert_equal [ nil ], job.ai_audio_transcript_words.distinct.pluck(:review_start)
  end

  test "続けて一続きと答えた候補は1つの素材にまとめ、放送の先頭からの題名を使う" do
    job = split!([ [ 0, 1_000 ], [ 2_000, 3_000 ], [ 4_000, 5_000 ], [ 6_000, 7_000 ] ])
    segments = review!(job, %w[次は 鶴橋 です。 終点です。]) do |ids|
      [ edit(ids[0]), edit(ids[1], continues_previous: true, joined_title: "途中まで"), edit(ids[2], continues_previous: true, joined_title: "鶴橋到着"), edit(ids[3], continues_previous: false) ]
    end
    assert_equal [ [ 0, 5_000 ], [ 6_000, 7_000 ] ], segments.pluck(:start_ms, :end_ms)
    assert_equal [ "次は鶴橋です。", "鶴橋到着" ], segments.first.ai_audio_analysis.summary.values_at("corrected_transcription", "filename_title")
  end

  test "尋ねていない境界・答えの無い境界・真偽でない答えは維持する" do
    cuts = [ nil, { may_continue: false, silence_ms: 3_001 }, { may_continue: true, silence_ms: 900 }, { may_continue: true, silence_ms: 900 } ]
    job = split!([ [ 0, 1_000 ], [ 4_000, 5_000 ], [ 6_000, 7_000 ], [ 8_000, 9_000 ] ], cuts: cuts)
    segments = review!(job, %w[一 二 三 四]) do |ids, input|
      assert_equal [ nil, nil, true, true ], input["items"].pluck("may_continue")
      [ edit(ids[0]), edit(ids[1], continues_previous: true), edit(ids[2]), edit(ids[3], continues_previous: "true") ]
    end
    assert_equal 4, segments.size
    assert_equal %w[not_eligible unanswered unanswered], job.reload.boundary_review["boundaries"].pluck("reason")
  end

  test "素材の長さの上限を超える結合はせず、途中から始まる素材には放送全体の題名を使わない" do
    job = split!([ [ 0, 150_000 ], [ 151_000, 290_000 ], [ 291_000, 310_000 ], [ 311_000, 312_000 ], [ 313_000, 613_000 ] ])
    segments = review!(job, %w[一 二 三 四 五]) do |ids, input|
      assert_nil input["items"].last["may_continue"], "2つだけで上限を超える境界は尋ねない"
      [ edit(ids[0]), *ids[1..3].map { |id| edit(id, title: "題#{id}", continues_previous: true, joined_title: "全体") }, edit(ids[4]) ]
    end
    assert_equal [ [ 0, 290_000 ], [ 291_000, 312_000 ], [ 313_000, 613_000 ] ], segments.pluck(:start_ms, :end_ms)
    assert_equal [ "全体", "題#{segments[1].id}" ], segments.first(2).map { |segment| segment.ai_audio_analysis.summary["filename_title"] }
    assert_equal %w[continues over_limit continues over_limit], job.reload.boundary_review["boundaries"].pluck("reason")
  end

  test "文字起こしが欠けた境界と発話の無い候補は尋ねない" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 6_000 ], [ 7_000, 8_000 ], [ 9_000, 10_000 ] ])
    lease = @batches.claim
    answer = result(lease, [ "まもなく2番線に", "電車は", "まいります。", "" ])
    answer["words"].pop
    answer["recovery"] = { "status" => "partial", "reasons" => [ "provider_incomplete" ], "missing" => [ { "start_ms" => 5_800, "end_ms" => 6_000 } ], "gaps" => [] }
    @batches.complete(lease[:id], lease[:lease_token], answer)
    assert_equal [ nil, true, nil, nil ], read_review!(job)["items"].pluck("may_continue")
    reasons = AiMaterials::MaterialFinalization.new.boundaries(job, job.ai_audio_segments.order(:position).to_a).pluck("reason")
    assert_equal [ nil, "transcript_missing", "no_speech" ], reasons
  end

  test "境界から離れていても、文字起こしの欠けた素材の前後は尋ねない" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 23_000 ], [ 24_000, 26_000 ], [ 27_000, 28_000 ] ])
    lease = @batches.claim
    answer = result(lease, %w[一 二 三 四])
    # 2つ目の素材の中ほど。どちらの境界からも5秒以上離れている。
    answer["recovery"] = { "status" => "partial", "reasons" => [ "provider_incomplete" ], "missing" => [ { "start_ms" => 11_000, "end_ms" => 13_000 } ], "gaps" => [] }
    @batches.complete(lease[:id], lease[:lease_token], answer)
    assert_equal [ nil, nil, nil, true ], read_review!(job)["items"].pluck("may_continue")
  end

  test "保存済みの補正結果は、モデルに渡す内容が変わったら使わない" do
    # 保存形式を指定したジョブでは、仮の素材名に録音名が付く。
    job = split!([ [ 0, 2_000 ], [ 3_000, 4_000 ] ], settings: { scope: "full", mode: "server", model: "auto", folder_mode: "original" })
    transcribe!([ "まもなく2番線に", "電車がまいります。" ])
    before = read_review!(job)
    review_state!(job, state: "waiting", error_code: "quota_waiting")
    lease = materials(:claim)
    publish(lease, "complete", lease["intervals"], offset: 0)
    key = -> { read_review!(job.reload)["content_key"] }
    assert_equal before["content_key"], key.(), "ファイルができただけでは変わらない"

    material = job.ai_audio_segments.order(:position).first.drive_item
    analysis = job.ai_audio_segments.order(:position).first.ai_audio_analysis
    changes = {
      "本文" => [ analysis, { transcription: "まもなく3番線に" } ], "録音名" => [ @source.reload, { name: "別の録音" } ],
      "フォルダ名" => [ job.output_folder, { name: "別のフォルダ" } ], "利用者が付けた素材名" => [ material, { name: "到着放送" } ]
    }
    changes.each do |label, (record, change)|
      previous = record.attributes.slice(*change.keys.map(&:to_s))
      record.update_columns(change)
      assert_not_equal before["content_key"], key.(), label
      record.update_columns(previous)
    end
    # 語の区切りはモデルに渡さず、文の照合は反映のときの語で行うので、本文が同じなら結果を使える。
    job.ai_audio_transcript_words.order(:origin_ms).first.update_columns(text: "まもなく2番線")
    assert_equal before["content_key"], key.()
  end

  test "振り分け先の候補が変わったら、保存済みの補正結果を使わない" do
    destination = @organization.drive_items.create!(name: "振り分け先", owner_user: @actor, item_type: :directory)
    job = split!([ [ 0, 2_000 ], [ 3_000, 4_000 ] ], settings: { scope: "full", mode: "server", model: "auto", routing: true }, destination: destination)
    transcribe!([ "まもなく2番線に", "電車がまいります。" ])
    before = read_review!(job)
    assert before.key?("destinations")
    @organization.drive_items.create!(name: "到着", owner_user: @actor, item_type: :directory, parent_id: job.destination_id)
    after = read_review!(job)
    assert_not_equal before["destinations"], after["destinations"]
    assert_not_equal before["content_key"], after["content_key"]
  end

  test "候補の境界をまたいで素材を決められなかった語は、結合した素材の語になる" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 4_000 ] ])
    lease = @batches.claim
    answer = result(lease, [ "まもなく2番線に", "電車がまいります。" ])
    answer["words"].insert(1, { "text" => "、", "timing" => "untimed", "bound_start_ms" => 500, "bound_end_ms" => 3_100 })
    answer["words"].each_with_index { |word, index| word["index"] = index }
    @batches.complete(lease[:id], lease[:lease_token], answer)
    assert_equal 1, job.ai_audio_transcript_words.where(ai_audio_segment_id: nil).count
    input = read_review!(job)
    ids = input["items"].pluck("id")
    apply_review!(job, input, [ edit(ids[0]), edit(ids[1], continues_previous: true) ])
    segment = job.ai_audio_segments.sole
    assert_equal [ segment.id ], job.ai_audio_transcript_words.distinct.pluck(:ai_audio_segment_id)
    assert_equal "まもなく2番線に、電車がまいります。", segment.ai_audio_analysis.transcription
  end

  test "名前を維持するジョブでは、結合しても題名を付けない" do
    job = split!([ [ 0, 1_000 ], [ 2_000, 3_000 ] ], settings: { scope: "full", mode: "server", model: "auto", keep_names: true })
    segments = review!(job, %w[次は 鶴橋です。]) { |ids| [ edit(ids[0]), edit(ids[1], continues_previous: true, joined_title: "鶴橋到着") ] }
    assert_equal [ [ 0, 3_000 ] ], segments.pluck(:start_ms, :end_ms)
    assert_equal "segment_001", segments.sole.drive_item.name
  end

  test "タグは素材を登録してから付け、結合した素材には元の候補すべてのタグを付ける" do
    @organization.ai_usage_policy.update!(proper_noun_correction: true, auto_tagging: true)
    job = split!([ [ 0, 1_000 ], [ 2_000, 3_000 ], [ 9_000, 10_000 ] ])
    tags = %w[到着 乗換].map { |name| @organization.tags.create!(name: name) }
    segments = review!(job, %w[次は 鶴橋です。 終点です。], ->(ids) { [ [ ids[0], tags[0] ], [ ids[1], tags[0] ], [ ids[1], tags[1] ], [ ids[2], tags[1] ] ].map { |id, tag| { item_id: id, tag_id: tag.id, name: tag.name } } }) do |ids|
      assert_equal 0, DriveItemTag.count
      [ edit(ids[0]), edit(ids[1], continues_previous: true), edit(ids[2]) ]
    end
    assert_equal [ tags.map(&:id), [ tags[1].id ] ], segments.map { |segment| DriveItemTag.where(drive_item_id: segment.drive_item_id).order(:tag_id).pluck(:tag_id) }
    assert_equal 3, AiAuditEvent.where(audio_job_id: job.id, operation: "material_publish").sole.details["tagged_count"]
  end

  test "結合した素材の再試行の上限は、元の候補の試行を合算しない" do
    job = split!(Array.new(6) { |index| [ index * 2_000, index * 2_000 + 1_000 ] })
    segment = review!(job, %w[次 は 鶴 橋 で す。]) { |ids| [ edit(ids[0]), *ids.drop(1).map { |id| edit(id, continues_previous: true) } ] }.sole
    analysis = segment.ai_audio_analysis
    assert_equal [ 6, 1 ], [ analysis.ai_audio_analysis_usages.where(operation: "transcription").count, analysis.ai_audio_analysis_usages.attempts("transcription").count ]
    3.times do
      analysis.update!(transcription_state: "failed")
      analysis.with_lock { AiMaterials::SegmentAnalyses.new.send(:enqueue_locked!, analysis, "transcription") }
      analysis.ai_audio_analysis_usages.where(state: "reserved").update_all(state: "unknown")
    end
    assert_raises(AiMaterials::SegmentAnalyses::Rejected) { AiMaterials::SegmentAnalyses.new.send(:enqueue_locked!, analysis, "transcription") }
  end

  test "失敗しても数える利用量は、結合した別の候補の試行と取り違えて減らない" do
    job = split!([ [ 0, 1_000 ], [ 2_000, 4_000 ] ])
    review!(job, %w[次は 鶴橋です。]) do |ids|
      analysis = AiAudioAnalysis.find_by!(ai_audio_segment_id: ids[0])
      analysis.ai_audio_analysis_usages.where(operation: "transcription").update_all(state: "unknown", refund_on_failure: false)
      [ edit(ids[0]), edit(ids[1], continues_previous: true) ]
    end
    assert_equal 3_000, AiAudioAnalysisUsage.counted.where(organization: @organization, operation: "transcription").sum(:audio_ms)
  end

  test "全体補正が失敗したら、候補のまま仮の名前で素材を作る" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 4_000 ] ])
    transcribe!([ "まもなく2番線に", "電車がまいります。" ])
    assert_nil materials(:claim)
    review_state!(job, state: "failed", error_code: "review_provider_failed")
    lease = materials(:claim)
    assert_equal [ [ 0, 2_000 ], [ 3_000, 4_000 ] ], lease["intervals"]
    assert_equal 200, publish(lease, "complete", lease["intervals"], offset: 0).status
    assert_equal %w[segment_001 segment_002], job.ai_audio_segments.order(:position).map { |segment| segment.drive_item.name }
    assert_equal [ "fallback", "review_failed" ], job.reload.boundary_review["decision"].values_at("decided_by", "reason")
    assert_equal [ "keep", "review_failed" ], job.boundary_review["boundaries"].sole.values_at("result", "reason")
  end

  test "全体補正が利用枠を待つ間に候補のまま素材を作り、再開した補正は本文と名前だけを反映して結合しない" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 4_000 ] ])
    transcribe!([ "まもなく2番線に", "電車がまいります。" ])
    before = read_review!(job)
    review_state!(job, state: "waiting", error_code: "quota_waiting")
    lease = materials(:claim)
    # 素材を作っている間に枠が戻っても、失敗にせず後で読み直させる。
    review_state!(job, state: "running")
    assert_equal 503, collection(job, "input").status
    review_state!(job, state: "waiting", error_code: "quota_waiting")
    assert_equal 200, publish(lease, "complete", lease["intervals"], offset: 0).status
    assert_equal "completed", job.reload.state

    after = read_review!(job)
    assert_equal [ nil, nil ], after["items"].pluck("may_continue"), "素材ができた後は尋ねない"
    assert_not_equal before["snapshot"], after["snapshot"]
    assert_equal before["content_key"], after["content_key"], "読む内容が同じなので、保存済みの結果を使える"
    ids = after["items"].pluck("id")
    # 待つ前に得ていた答えが残っていても、結合しない。
    apply_review!(job, after, [ edit(ids[0], title: "到着"), edit(ids[1], title: "電車", continues_previous: true, joined_title: "全体") ])
    segments = job.ai_audio_segments.reload.order(:position)
    assert_equal [ [ 0, 2_000 ], [ 3_000, 4_000 ] ], segments.pluck(:start_ms, :end_ms)
    assert_equal %w[001-到着 002-電車], segments.map { |segment| segment.drive_item.name }
    assert_equal "review_quota_waiting", job.reload.boundary_review.dig("decision", "reason")
    assert_nil materials(:claim)
  end

  test "全体補正が動かないときは、待ち続けずに候補のまま素材を作る" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 4_000 ] ])
    transcribe!([ "まもなく2番線に", "電車がまいります。" ])
    connection.execute("UPDATE ai_audio_collection_reviews SET updated_at = now() - interval '2 hours'")
    assert_nil materials(:claim), "文字起こしが終わったばかりなら待つ"
    job.ai_audio_transcription_batches.update_all(updated_at: 2.hours.ago)
    assert_equal 2, materials(:claim)["intervals"].size
    assert_equal "review_stalled", job.reload.boundary_review.dig("decision", "reason")
  end

  test "一部の文字起こしに失敗したら候補のまま素材を作り、後の再試行は確定した素材に入る" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 4_000 ], [ 5_000, 6_000 ] ], maximum_batch_ms: 3_500)
    first, second = job.ai_audio_transcription_batches.order(:position).to_a
    assert_equal 2, first.segment_ids.size
    lease = @batches.claim
    @batches.complete(lease[:id], lease[:lease_token], result(lease, [ "まもなく2番線に", "電車が" ]))
    failed = @batches.claim
    assert_equal second.id, failed[:id]
    @batches.fail(failed[:id], failed[:lease_token], { "reason" => "gateway_http_error", "retryable" => true })

    work = materials(:claim)
    assert_equal [ [ 0, 2_000 ], [ 3_000, 4_000 ], [ 5_000, 6_000 ] ], work["intervals"]
    assert_equal %w[transcription_unavailable transcription_unavailable], job.reload.boundary_review["boundaries"].pluck("reason")
    assert_equal 200, publish(work, "complete", work["intervals"], offset: 0).status

    assert @batches.retry(job.reload)
    lease = @batches.claim
    @batches.complete(lease[:id], lease[:lease_token], result(lease, [ "まいります。" ]))
    assert_equal %w[succeeded succeeded succeeded], job.ai_audio_segments.reload.order(:position).map { |segment| segment.ai_audio_analysis.reload.transcription_state }
    assert_nil materials(:claim), "確定した素材は作り直さない"
  end

  test "文字起こしに送る範囲と予約は、分割と同時に素材を作るときと変わらない" do
    intervals = [ [ 0, 2_000 ], [ 3_500, 6_000 ] ]
    deferred = split!(intervals)
    other = create_audio!
    direct = split!(intervals, source: other, deferred: false)
    assert_equal [ "completed", nil ], direct.values_at(:state, :material_phase)
    shape = ->(job) { job.ai_audio_transcription_batches.order(:position).map { |batch| [ batch.duration_ms, batch.parts, batch.segment_ids.size ] } }
    assert_equal shape.(direct), shape.(deferred)
    @batches.lease(limit: 10, per_owner: 10).each { |lease| @batches.permit(lease[:id], lease[:lease_token]) }
    charged = ->(job) { AiAudioAnalysisUsage.joins(ai_audio_analysis: :ai_audio_segment).where(ai_audio_segments: { ai_audio_job_id: job.id }).sum(:audio_ms) }
    assert_equal [ 4_500, 4_500 ], [ charged.(direct), charged.(deferred) ]
  end

  test "素材を作る途中で止まっても、確定した区間と名前の続きから再開し、同じ素材を二重に作らない" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 4_000 ], [ 5_000, 6_000 ], [ 7_000, 8_000 ] ])
    transcribe!([ "次は", "鶴橋です。", "次は今里です。", "終点です。" ])
    input = read_review!(job)
    ids = input["items"].pluck("id")
    apply_review!(job, input, [ edit(ids[0]), edit(ids[1], continues_previous: true, joined_title: "鶴橋"), edit(ids[2], title: "今里"), edit(ids[3], title: "終点") ])
    lease = materials(:claim)
    intervals = lease["intervals"]
    assert_equal 200, publish(lease, "segments", intervals.first(1), offset: 0).status
    # 応答が届かず同じ部分を送り直しても、登録済みの素材は増えない。
    assert_equal 422, publish(lease, "segments", intervals.first(1), offset: 0).status
    assert_equal 422, publish(lease, "complete", [ [ 5_000, 6_500 ] ], offset: 1).status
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
      assert_equal [ intervals, 1 ], resumed.values_at("intervals", "published_segments")
      assert_equal 200, publish(resumed, "complete", intervals.drop(1), offset: 1).status
    end
    assert_equal "completed", job.reload.state
    assert_equal made, job.ai_audio_segments.order(:position).first.drive_item_id
    assert_equal %w[001-鶴橋 002-今里 003-終点], job.ai_audio_segments.order(:position).map { |segment| segment.drive_item.name }
    assert_equal 3, @organization.drive_items.where(extension: "mp3").count
  end

  test "候補を分けて受け取る途中で失敗した分割は、候補の続きから再開する" do
    lease = start!
    assert_equal 200, post_split(lease, "segments", [ [ 0, 1_000 ] ], offset: 0, deferred: true).status
    assert_equal 422, post_split(lease, "complete", [ [ 2_000, 3_000 ] ], offset: 1, deferred: false).status, "候補とファイルを混ぜない"
    [ [], [ { may_continue: "yes", silence_ms: 1 } ], [ { may_continue: true, silence_ms: -1 } ] ].each do |cuts|
      assert_equal 422, post_split(lease, "complete", [ [ 2_000, 3_000 ] ], offset: 1, deferred: true, cuts: cuts).status
    end
    AiMaterials::WorkerJobs.new.fail(job_id: lease[:id], token: lease[:lease_token])
    job = AiAudioJob.find(lease[:id])
    job.update!(state: "queued", error_code: nil)
    lease = with_review("0") { AiMaterials::WorkerJobs.new.claim }
    assert_equal [ 1, 1_000, true ], [ *lease.values_at(:published_segments, :published_until_ms), lease.dig(:split_options, "defer_materials") ]
    assert_equal 200, post_split(lease, "complete", [ [ 2_000, 3_000 ] ], offset: 1, deferred: true, cuts: [ { may_continue: true, silence_ms: 1_200 } ]).status
    assert_equal [ "transcribing", 2 ], [ job.reload.material_phase, job.ai_audio_segments.count ]
    assert_equal [ [ nil, nil ], [ true, 1_200 ] ], job.ai_audio_segments.order(:position).pluck(:may_continue, :silence_before_ms)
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

  test "文字起こしの利用枠の回復待ちを取り消すと、候補のまま素材を作る" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 4_000 ] ])
    lease = @batches.claim
    @batches.fail(lease[:id], lease[:lease_token], { "quota" => true, "reason" => "quota_rpd", "retry_at" => 5.hours.from_now.iso8601 })
    assert_nil materials(:claim)
    assert_equal [ "transcription" ], AiMaterials::QuotaWaitCancel.call(job, actor: @actor, via: "uploader")
    assert_equal [ [ 0, 2_000 ], [ 3_000, 4_000 ] ], materials(:claim)["intervals"]
  end

  test "元音声が補正の後に差し替えられていたら、素材を作らずに理由を残す" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 4_000 ] ])
    transcribe!([ "次は", "鶴橋です。" ])
    input = read_review!(job)
    apply_review!(job, input, input["items"].map { |item| edit(item["id"]) })
    @source.update!(file_hash: "c" * 64)
    assert_nil materials(:claim)
    assert_equal [ "failed", "source_unavailable", "finalizing" ], job.reload.values_at(:state, :error_code, :material_phase)
  end

  test "全体補正を行わないジョブと設定で止めたときは、これまでどおり分割と同時に素材を作る" do
    options = ->(settings) { start!(source: create_audio!, settings: settings).fetch(:split_options) }
    full = { scope: "full", mode: "server", model: "auto" }
    assert options.(full)["defer_materials"]
    assert_not options.({ scope: "split" }).key?("defer_materials")
    assert_not options.({ scope: "transcription", mode: "server", model: "auto" }).key?("defer_materials")
    assert_not options.({ **full, naming_only: true }).key?("defer_materials")
    assert_not with_review("0") { options.(full) }.key?("defer_materials")
    configure_ai!(@organization, { "enabled" => true, "transcription" => "cloud", "gemini" => true }, provider: "whisper")
    lease = start!(source: create_audio!, settings: full)
    assert_not lease[:split_options].key?("defer_materials")
    assert_equal 422, post_split(lease, "complete", [ [ 0, 1_000 ] ], offset: 0, deferred: true).status, "求めていない候補は受け付けない"
  end

  test "システム管理者は判断の経過を読め、境界の本文は閲覧を記録する応答だけに含める" do
    job = split!([ [ 0, 2_000 ], [ 3_000, 4_000 ] ])
    stage = ->(key) { AiMaterials::Tracing::JobTrace.new(job.reload).to_h[:stages].find { |entry| entry[:key] == key }.slice(:status, :reason) }
    transcribe!([ "まもなく2番線に", "電車がまいります。" ])
    assert_equal "succeeded", stage.("transcription")[:status]
    input = read_review!(job)
    ids = input["items"].pluck("id")
    apply_review!(job, input, [ edit(ids[0]), edit(ids[1], continues_previous: true, joined_title: "到着") ], folder: "到着放送")
    assert_equal [ "succeeded", "running", "running" ], [ stage.("text_correction"), stage.("split"), stage.("naming") ].pluck(:status), "名前は素材を登録するときに付く"
    lease = materials(:claim)
    publish(lease, "complete", lease["intervals"], offset: 0)
    assert_equal %w[succeeded succeeded], [ stage.("split"), stage.("naming") ].pluck(:status)
    trace = AiMaterials::Tracing::JobTrace.new(job.reload).to_h
    boundaries = trace.fetch(:material_boundaries)
    assert_equal [ "finalized", [ [ 0, 2_000 ], [ 3_000, 4_000 ] ], [ [ 0, 4_000 ] ] ], boundaries.values_at(:phase, :candidates, :segments)
    assert_equal [ "merge", "continues", 1_000, true ], boundaries[:boundaries].sole.values_at("result", "reason", "silence_ms", "continues_previous")
    assert_not_includes trace.to_json, "2番線"
    assert_equal [ 1, 4_000 ], trace[:audio].values_at("material_count", "material_ms")
    page = AiMaterials::Tracing::JobTranscripts.new(job).page(1)
    assert_equal [ "まもなく2番線に", "電車がまいります。" ], page[:material_boundaries].sole.values_at("left", "right")
  end

  private

  def connection = ApplicationRecord.connection

  def with_review(value)
    previous = ENV["MITSUBACHI_AI_BOUNDARY_REVIEW"]
    ENV["MITSUBACHI_AI_BOUNDARY_REVIEW"] = value
    yield
  ensure
    ENV["MITSUBACHI_AI_BOUNDARY_REVIEW"] = previous
  end

  # 文字起こしから素材の登録までを通し、確定した区間を返す。ブロックは区間の ID と入力を受け取り、全体補正の結果を返す。
  def review!(job, texts, tags = nil)
    transcribe!(texts)
    input = read_review!(job)
    ids = input["items"].pluck("id")
    apply_review!(job, input, yield(ids, input), tags: tags&.call(ids))
    lease = materials(:claim)
    assert_equal 200, publish(lease, "complete", lease["intervals"], offset: 0).status, internal.last_response.body
    job.ai_audio_segments.reload.order(:position).includes(:drive_item, :ai_audio_analysis).load
  end

  def review_state!(job, state:, error_code: nil)
    lease = state.in?(%w[running applying]) ? "'#{TOKEN}', now() + interval '5 minutes'" : "NULL, NULL"
    connection.execute("UPDATE ai_audio_collection_reviews SET state = '#{state}', error_code = #{connection.quote(error_code)}, updated_at = now(), " \
      "(lease_token, lease_expires_at) = (SELECT #{lease.sub("NULL, NULL", "NULL::text, NULL::timestamptz")}) WHERE audio_job_id = #{job.id}")
  end

  def collection(job, action)
    internal.header("X-AI-Lease", TOKEN)
    internal.post("/internal/ai/v1/collections/#{job.id}/#{action}")
    internal.last_response
  end

  def read_review!(job)
    review_state!(job, state: "running")
    response = collection(job, "input")
    assert_equal 200, response.status, response.body
    JSON.parse(response.body)["data"]
  end

  def apply_review!(job, input, items, tags: nil, folder: nil)
    review_state!(job, state: "applying")
    plan = { folder_title: folder, items: items, **(tags ? { tags: tags } : {}) }
    connection.execute("UPDATE ai_audio_collection_reviews SET input = #{connection.quote(input.to_json)}, result = #{connection.quote(plan.to_json)} WHERE audio_job_id = #{job.id}")
    response = collection(job, "apply")
    assert_equal 200, response.status, response.body
  end

  def edit(id, title: nil, summary: "要約", text: nil, **more)
    { id: id, title: title, summary: summary, text: text, formatted: nil, model: "gemini-3.5-flash-lite", **more }
  end

  def start!(source: @source, settings: nil, destination: nil)
    input = { "source_ids" => [ source.id ], "submission_id" => SecureRandom.uuid, "organize" => true }
    input["settings"] = settings.deep_stringify_keys if settings
    input["destination_id"] = destination.id if destination
    AiMaterials::StartSubmission.new(user: @actor, membership: @membership, organization: @organization, mode: "drive", input: input).call
    AiMaterials::WorkerJobs.new.claim
  end

  def split!(intervals, source: @source, deferred: true, maximum_batch_ms: AiMaterials::BatchTranscription::MAXIMUM_MS, cuts: nil, settings: nil, destination: nil)
    lease = start!(source: source, settings: settings, destination: destination)
    assert lease.dig(:split_options, "defer_materials")
    response = post_split(lease, "complete", intervals, offset: 0, deferred: deferred, batches: plan(intervals, maximum_batch_ms), cuts: cuts)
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

  # cuts: Go と同じく候補ごとに、直前との間。省くと、すべての境界を尋ねる（無音は区間の間）。
  def post_split(lease, action, intervals, offset:, deferred:, batches: nil, cuts: nil)
    body = { intervals: intervals.to_json, offset: offset.to_s, recognition: intervals.map { |from, to| [ [ 0, to - from ] ] }.to_json }
    if deferred
      cuts ||= intervals.each_with_index.map { |(from, _), index| index.zero? && offset.zero? ? nil : { may_continue: true, silence_ms: index.zero? ? 0 : from - intervals[index - 1].last } }
      body.merge!(deferred: "true", cuts: cuts.to_json)
    else
      body[:files] = intervals.map { mp3 }
    end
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
