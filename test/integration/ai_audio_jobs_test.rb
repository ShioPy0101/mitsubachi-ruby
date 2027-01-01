require "test_helper"

class AiAudioJobsTest < ActionDispatch::IntegrationTest
  setup do
    @actor = users(:one)
    @organization = organizations(:one)
    @path = "/api/v1/organizations/#{@organization.id}/ai_audio_jobs"
    @membership = @actor.active_membership_for(@organization)
    configure_ai!(@organization, { "enabled" => true })
    @saved_paths = []
    sign_in_with_magic_link(@actor)
  end

  teardown do
    @saved_paths.each { |path| FileUtils.rm_f(path) }
  end

  test "語を件数やバイト数で切り詰めず、補正で結合しても語の時刻と原文を保持する" do
    segment = create_analysis_segment!
    segment.update!(end_ms: 400_000)
    texts = Array.new(300) { |i| "文章#{i}#{'あ' * 50}" }
    timestamps = texts.each_with_index.map { |text, i| { "start" => i, "end" => i + 0.5, "text" => text } }
    analysis = segment.create_ai_audio_analysis!(source_sha256: "b" * 64, transcription: texts.join, transcription_segments: timestamps)
    store_words!(analysis)
    assert_equal 300, analysis.ai_audio_transcript_words.count
    corrected = texts.join.sub(texts[0] + texts[1], "統合した文章")
    AiMaterials::TranscriptCorrections.correct!(analysis, corrected)
    first, second, third = analysis.ai_audio_transcript_words.order(:position).first(3)
    assert_equal [ first.id, first.id, nil ], [ first, second, third ].map(&:group_leader_id)
    assert_equal "統合した文章", first.corrected_text
    assert_equal [ [ 0, 500, texts[0] ], [ 1000, 1500, texts[1] ] ], [ first, second ].map { |word| [ word.start_ms, word.end_ms, word.text ] }
  end

  # 語が空白を持つとき（Gemini）も、持たないときも、補正の前後で空白は変わらない。
  test "外国語の文の一部を補正しても、前後の空白を保つ" do
    source = "We stop at Kayashima, and after Kitahama Kyobashi stations."
    {
      "We stop at 萱島, and after 北浜 京橋 stations." => [ %w[Kayashima 萱島], %w[Kitahama 北浜], %w[Kyobashi 京橋] ],
      "We stop at Kayashina, and after Kitahama Kyobashi stations." => [ %w[Kayashima Kayashina] ],
      "We stop at 가야시마, and after Kitahama Kyobashi stations." => [ %w[Kayashima 가야시마] ]
    }.each do |expected, changes|
      [ source.split(" "), source.scan(/\s?\S+/), source.scan(/\S+\s?/) ].each do |texts|
        segment = create_analysis_segment!
        segment.update!(end_ms: 10_000)
        timestamps = texts.each_with_index.map { |text, i| { "start" => i * 0.5, "end" => i * 0.5 + 0.4, "text" => text } }
        analysis = segment.create_ai_audio_analysis!(source_sha256: "b" * 64, transcription_state: "succeeded", transcription: source, transcription_segments: timestamps)
        store_words!(analysis)
        AiMaterials::TranscriptCorrections.correct!(analysis, expected, changes: changes.map { |before, after| { "before" => before, "after" => after } })
        AiMaterials::TranscriptSentences.rebuild!(segment.ai_audio_job)
        assert_equal [ expected ], segment.ai_audio_job.ai_audio_transcript_sentences.order(:position).pluck(:text), texts.inspect
        assert_equal texts, analysis.ai_audio_transcript_words.order(:position).pluck(:text)
      end
    end
  end

  test "補正しない外国語の語が持つ空白も、文に残す" do
    texts = [ "다음", " 역은", " 서울입니다.", " Next", " stop", " is", " No. 3.", " 5" ]
    segment = create_analysis_segment!
    segment.update!(end_ms: 10_000)
    timestamps = texts.each_with_index.map { |text, i| { "start" => i * 0.5, "end" => i * 0.5 + 0.4, "text" => text } }
    store_words!(segment.create_ai_audio_analysis!(source_sha256: "b" * 64, transcription_state: "succeeded", transcription: texts.join, transcription_segments: timestamps))
    AiMaterials::TranscriptSentences.rebuild!(segment.ai_audio_job)
    assert_equal [ "다음 역은 서울입니다.", "Next stop is No. 3. 5" ], segment.ai_audio_job.ai_audio_transcript_sentences.order(:position).pluck(:text)
  end

  test "アクセント記号の付く語の間にも空白を入れ、日本語の間には入れない" do
    assert_equal "Bonjour été à Paris", AiMaterials::TranscriptWords.join(%w[Bonjour été à Paris])
    assert_equal "次は京橋です。Next stop", AiMaterials::TranscriptWords.join(%w[次は 京橋 です。 Next stop])
  end

  test "全体補正の文の区切りは文の根拠として残し、句読点の無いところを区切る" do
    segment = create_analysis_segment!
    segment.update!(end_ms: 10_000)
    texts = %w[今日は 晴れです。 明日は 雨です。]
    timestamps = texts.each_with_index.map { |text, i| { "start" => i, "end" => i + 0.5, "text" => text } }
    analysis = segment.create_ai_audio_analysis!(source_sha256: "b" * 64, transcription_state: "succeeded", transcription: texts.join, transcription_segments: timestamps)
    store_words!(analysis)
    job = segment.ai_audio_job
    before = analysis.ai_audio_transcript_words.order(:position).pluck(:start_ms, :end_ms, :text)
    sentences = -> { job.ai_audio_transcript_sentences.order(:position).pluck(:text, :start_basis) }
    assert_equal [ [ "今日は晴れです。", "first" ], [ "明日は雨です。", "punctuation" ] ], sentences.call

    AiMaterials::TranscriptCorrections.correct!(analysis, nil, breaks: [ 3 ])
    AiMaterials::TranscriptSentences.rebuild!(job)
    words = analysis.ai_audio_transcript_words.order(:position).to_a
    assert_equal before, words.map { |word| [ word.start_ms, word.end_ms, word.text ] }
    # 素材の最初の語は、文の始まりと答えたときだけ根拠を持つ。
    assert_equal [ nil, false, true, false ], words.map(&:review_start)
    assert_equal [ [ "今日は晴れです。", "first" ], [ "明日は雨です。", "punctuation" ] ], sentences.call

    # 区切りは集合として読む（順序・重複は問わない）。範囲外を含む答えは使わない。
    AiMaterials::TranscriptCorrections.correct!(analysis, nil, breaks: [ 3, 1, 3 ])
    assert_equal [ true, false, true, false ], analysis.ai_audio_transcript_words.order(:position).pluck(:review_start)
    AiMaterials::TranscriptCorrections.correct!(analysis, nil, breaks: [ 2, 5 ])
    assert_equal [ true, false, true, false ], analysis.ai_audio_transcript_words.order(:position).pluck(:review_start)

    # 全体補正が文の始まりとした語は、句読点が無くても区切る。続きという判断（区切りに含めない）は、
    # 句読点のある区切りを消さない。全体補正の番号はずれることがあるため。
    AiMaterials::TranscriptCorrections.correct!(analysis, texts.join.sub("晴れ", "快晴"), breaks: [ 2 ])
    AiMaterials::TranscriptSentences.rebuild!(job)
    assert_equal [ [ "今日は", "first" ], [ "快晴です。", "review" ], [ "明日は雨です。", "punctuation" ] ], sentences.call
  end

  test "時刻の無い語・ゼロ長の語も保存し、文の範囲にはありうる範囲を含める" do
    segment = create_analysis_segment!
    job = segment.ai_audio_job
    segment.update!(start_ms: 0, end_ms: 10_000)
    analysis = segment.create_ai_audio_analysis!(source_sha256: "b" * 64, transcription_state: "succeeded", transcription: "前不明後。",
      transcription_segments: [ { "start" => 1, "end" => 1, "text" => "前" }, { "text" => "不明" },
        { "start" => 3, "end" => 3.5, "text" => "後。" } ])
    store_words!(analysis)
    words = analysis.ai_audio_transcript_words.order(:position).to_a
    assert_equal [ [ "timed", 1000, 1000 ], [ "untimed", nil, nil ], [ "timed", 3000, 3500 ] ], words.map { |word| [ word.timing, word.start_ms, word.end_ms ] }
    assert_equal [ 0, 10_000 ], words.second.values_at(:bound_start_ms, :bound_end_ms)
    sentence = job.ai_audio_transcript_sentences.sole
    assert_equal [ "前不明後。", 0, 10_000, false ], sentence.values_at(:text, :start_ms, :end_ms, :precise)
  end

  test "元音声の文字起こしをページ単位で閲覧し他組織のジョブを拒否する" do
    segment = create_analysis_segment!
    job = segment.ai_audio_job
    job.source.update!(file_hash: "a" * 64)
    job.update!(processing_options: { "naming_only" => true }, source_sha256: "a" * 64, source_duration_ms: 1000)
    segment.update!(drive_item: job.source)
    analysis = segment.create_ai_audio_analysis!(source_sha256: "a" * 64, transcription_state: "succeeded",
      transcription: "文章", transcription_segments: [ { "start" => 0.2, "end" => 0.7, "text" => "文章" } ])
    store_words!(analysis)
    path = "/api/v1/organizations/#{@organization.id}/drive_items/#{job.source_id}/audio_transcripts"
    get path
    assert_response :ok
    assert_equal job.id, response.parsed_body.fetch("data").sole.fetch("id")
    get "#{path}/#{job.id}/spans"
    assert_response :ok
    assert_equal [ [ 200, 700 ] ], response.parsed_body.dig("data", "spans").sole.fetch("source_ranges")
    get "#{path}/#{job.id + 1}/spans"
    assert_response :not_found
  end

  test "長時間録音の素材・文章区間と全文を取得し、補正のある範囲だけに表示を限定しない" do
    segment = create_analysis_segment!
    job = segment.ai_audio_job
    job.source.update!(file_hash: "a" * 64)
    job.update!(processing_options: { "naming_only" => true }, source_sha256: "a" * 64, source_duration_ms: 2_793_142)
    segment.update!(drive_item: job.source, start_ms: 150_000, end_ms: 160_000)
    positions = [ 150_000, 1_400_000, 2_715_000 ]
    positions.each_with_index do |start, index|
      item = index.zero? ? segment : job.ai_audio_segments.create!(drive_item: job.source, position: index + 1, start_ms: start, end_ms: start + 10_000)
      analysis = item.create_ai_audio_analysis!(source_sha256: "a" * 64, transcription_state: "succeeded", summary_state: "succeeded",
        transcription: "お客様はご注意ください。次は終点です。", summary: { "summary" => "注意と終点の案内" },
        transcription_segments: [ { "start" => 0.1, "end" => 0.3, "text" => "お客様" }, { "start" => 0.3, "end" => 0.4, "text" => "は" },
          { "start" => 0.5, "end" => 2.0, "text" => "ご注意ください。" }, { "start" => 3.5, "end" => 5.0, "text" => "次は終点です。" } ])
      store_words!(analysis)
    end
    query = AiMaterials::TranscriptQuery.new(organization: @organization, source: job.source)
    data = query.materials_page(job, 1)
    assert_equal positions, data.fetch(:materials).pluck(:start_ms)
    assert_equal 3, data.fetch(:transcription).scan("お客様はご注意ください。").size
    data.fetch(:materials).each do |material|
      assert_equal [ "お客様はご注意ください。", "次は終点です。" ], material.fetch(:sentences).pluck(:text)
      assert_equal material[:start_ms] + 100, material[:sentences].first[:start_ms]
      assert_equal "注意と終点の案内", material[:summary]
    end
    chosen = data.fetch(:materials).last
    token = AiMaterials::TranscriptExport.issue!(query: query, job: job, user: @actor, ids: [ chosen[:id] ], selection: "materials", before_ms: 0, after_ms: 0).fetch(:token)
    AiMaterials::TranscriptExport.authorize!(query: query, token: token, user: @actor, origin: export_origin)
    assert_equal [ [ 2_715_000, 2_725_000 ] ], AiMaterials::TranscriptExport.claim!(token).fetch(:ranges)
  end

  test "短い無音と素材境界を越える文章を一つの元音声区間として返す" do
    segment = create_analysis_segment!
    job = segment.ai_audio_job
    job.source.update!(file_hash: "a" * 64)
    job.update!(processing_options: { "naming_only" => true }, source_sha256: "a" * 64, source_duration_ms: 10_000)
    segment.update!(drive_item: job.source, start_ms: 1000, end_ms: 4000)
    subsequent = job.ai_audio_segments.create!(drive_item: job.source, position: 2, start_ms: 4250, end_ms: 8000)
    first = segment.create_ai_audio_analysis!(source_sha256: "a" * 64, transcription_state: "succeeded",
      transcription: "次の駅でお降りの", transcription_segments: [
        { "start" => 0.1, "end" => 0.5, "text" => "次の駅で" },
        { "start" => 1.6, "end" => 2.8, "text" => "お降りの" }
      ])
    second = subsequent.create_ai_audio_analysis!(source_sha256: "a" * 64, transcription_state: "succeeded",
      transcription: "方はお知らせください。次の案内です。", transcription_segments: [
        { "start" => 0.1, "end" => 0.5, "text" => "方は" },
        { "start" => 0.6, "end" => 1.4, "text" => "お知らせください。" },
        { "start" => 1.5, "end" => 2.5, "text" => "次の案内です。" }
      ])
    [ first, second ].each { |analysis| store_words!(analysis) }
    query = AiMaterials::TranscriptQuery.new(organization: @organization, source: job.source)
    page = query.materials_page(job, 1)
    sentence, next_sentence = page.fetch(:sentences)
    assert_equal "次の駅でお降りの方はお知らせください。", sentence[:text]
    assert_equal "次の案内です。", next_sentence[:text]
    assert_equal [ 1100, 5650 ], sentence.values_at(:start_ms, :end_ms)
    assert_equal [ [ 1100, 5650 ] ], sentence[:source_ranges]
    assert_equal sentence, page[:materials][0][:sentences].sole
    assert_equal sentence, page[:materials][1][:sentences].first
    assert_equal [ sentence ], query.selected_sentences(job, [ sentence[:id] ])
    token = AiMaterials::TranscriptExport.issue!(query: query, job: job, user: @actor, ids: [ sentence[:id] ], selection: "sentences", before_ms: 0, after_ms: 0).fetch(:token)
    AiMaterials::TranscriptExport.authorize!(query: query, token: token, user: @actor, origin: export_origin)
    assert_equal [ [ 1100, 5650 ] ], AiMaterials::TranscriptExport.claim!(token).fetch(:ranges)
  end

  test "ページ境界を越える文章のIDと結果が重複しない" do
    segment = create_analysis_segment!
    job = segment.ai_audio_job
    job.source.update!(file_hash: "a" * 64)
    job.update!(processing_options: { "naming_only" => true }, source_sha256: "a" * 64, source_duration_ms: 30_000)
    segment.update!(drive_item: job.source, start_ms: 0, end_ms: 100)
    2.upto(101) do |position|
      start_ms = (position - 1) * 200
      item = job.ai_audio_segments.create!(drive_item: job.source, position: position, start_ms: start_ms, end_ms: start_ms + 100)
      next if position < 100

      text = position == 100 ? "一文が" : "続きます。"
      analysis = item.create_ai_audio_analysis!(source_sha256: "a" * 64, transcription_state: "succeeded",
        transcription: text, transcription_segments: [ { "start" => 0.01, "end" => 0.09, "text" => text } ])
      store_words!(analysis)
    end
    query = AiMaterials::TranscriptQuery.new(organization: @organization, source: job.source)
    first, second = query.materials_page(job, 1), query.materials_page(job, 2)
    sentence = first[:sentences].sole
    assert_equal "一文が続きます。", sentence[:text]
    assert_empty second[:sentences]
    assert_equal sentence, second[:materials].sole[:sentences].sole
    assert_equal [ sentence ], query.selected_sentences(job, [ sentence[:id] ])
  end

  test "文章区間の本文を直すとAIの本文と元の時刻を残し、追記だけの履歴から差分の基と復元を返す" do
    segment = create_analysis_segment!
    job = segment.ai_audio_job
    job.source.update!(file_hash: "a" * 64)
    job.update!(processing_options: { "naming_only" => true }, source_sha256: "a" * 64, source_duration_ms: 10_000)
    segment.update!(drive_item: job.source, start_ms: 1000, end_ms: 9000)
    analysis = segment.create_ai_audio_analysis!(source_sha256: "a" * 64, transcription_state: "succeeded",
      transcription: "次は新得です。お忘れ物のないように。", transcription_segments: [
        { "start" => 0.5, "end" => 2.0, "text" => "次は新得です。" }, { "start" => 3.0, "end" => 5.0, "text" => "お忘れ物のないように。" } ])
    store_words!(analysis)
    path = "/api/v1/organizations/#{@organization.id}/drive_items/#{job.source_id}/audio_transcripts/#{job.id}"
    get "#{path}/spans", params: { view: "materials" }
    first, second = response.parsed_body.dig("data", "sentences")
    assert_equal [ "次は新得です。", 0 ], first.values_at("text", "revision")
    words = AiAudioTranscriptWord.where(ai_audio_job_id: job.id).order(:origin_ms, :position).pluck(:id, :text, :start_ms, :end_ms)

    get "#{path}/sentences/#{first["id"]}/revisions"
    assert_response :ok
    assert_equal({ "text" => "次は新得です。", "start_ms" => first["start_ms"], "end_ms" => first["end_ms"] }, response.parsed_body.dig("data", "original"))
    assert_empty response.parsed_body.dig("data", "revisions")

    post "#{path}/sentences/#{first["id"]}/revisions", params: { text: "次は新得です、新得です。", base_revision: 0 }, as: :json
    assert_response :created
    assert_equal 1, response.parsed_body.dig("data", "head")
    post "#{path}/sentences/#{first["id"]}/revisions", params: { text: "次は新得に停まります。", base_revision: 1 }, as: :json
    assert_response :created
    # 古いリビジョンを基にした修正は受け付けず、最新を返す。
    post "#{path}/sentences/#{first["id"]}/revisions", params: { text: "上書き", base_revision: 1 }, as: :json
    assert_response :conflict
    assert_equal 2, response.parsed_body.dig("error", "details", "current", "head")

    # AI の出力（語・文章区間）は変わらない。表示は直した本文。
    assert_equal words, AiAudioTranscriptWord.where(ai_audio_job_id: job.id).order(:origin_ms, :position).pluck(:id, :text, :start_ms, :end_ms)
    assert_equal "次は新得です。", AiAudioTranscriptSentence.find(first["id"]).text
    get "#{path}/spans", params: { view: "materials" }
    assert_equal [ "次は新得に停まります。", 2 ], response.parsed_body.dig("data", "sentences", 0).values_at("text", "revision")
    assert_equal [ "お忘れ物のないように。", 0 ], response.parsed_body.dig("data", "sentences", 1).values_at("text", "revision")

    # 文章区間が作り直されて ID が変わっても、同じ語の範囲の修正は残る。
    AiMaterials::TranscriptSentences.rebuild!(job)
    rebuilt = job.ai_audio_transcript_sentences.order(:position).first
    refute_equal first["id"], rebuilt.id
    get "#{path}/spans", params: { view: "materials" }
    assert_equal "次は新得に停まります。", response.parsed_body.dig("data", "sentences", 0, "text")

    # AI の本文（0）へ戻すのも新しいリビジョン。履歴は消えない。
    post "#{path}/sentences/#{rebuilt.id}/revisions", params: { restore_revision: 0, base_revision: 2 }, as: :json
    assert_response :created
    data = response.parsed_body.fetch("data")
    assert_equal 3, data["head"]
    assert_equal [ [ 1, 0, "次は新得です、新得です。", nil ], [ 2, 1, "次は新得に停まります。", nil ], [ 3, 2, "次は新得です。", 0 ] ],
      data["revisions"].map { |revision| revision.values_at("number", "parent", "text", "restored_from") }
    assert_equal [ @actor.id ], data["revisions"].map { |revision| revision.dig("user", "id") }.uniq
    assert(data["revisions"].all? { |revision| revision["created_at"].present? })
    post "#{path}/sentences/#{rebuilt.id}/revisions", params: { restore_revision: 1, base_revision: 3 }, as: :json
    assert_equal [ "次は新得です、新得です。", 1 ], response.parsed_body.dig("data", "revisions").last.values_at("text", "restored_from")
    assert_raises(ActiveRecord::ReadOnlyRecord) { AiAudioTranscriptRevision.first.update!(text: "改ざん") }

    [ { text: "", base_revision: 4 }, { text: "a" * 10_001, base_revision: 4 }, { restore_revision: 9, base_revision: 4 }, { text: "x" } ].each do |body|
      post "#{path}/sentences/#{rebuilt.id}/revisions", params: body, as: :json
      assert_response :unprocessable_entity, body.inspect
    end
    get "#{path}/sentences/0/revisions"
    assert_response :not_found
    assert_equal 4, AiAudioTranscriptRevision.count
  end

  test "補正前の文字起こしは対象の文章区間の語だけを順につなぎ、語が無ければ返さない" do
    job = create_corrected_transcript!
    first, second = job.ai_audio_transcript_sentences.order(:position).to_a
    assert_equal [ "次は新得です。", "Next stopです。" ], [ first.text, second.text ]
    assert_equal "次は心得です。", AiMaterials::TranscriptRevisions.raw_text(job, first)
    assert_equal "Next stopです。", AiMaterials::TranscriptRevisions.raw_text(job, second)

    AiAudioTranscriptWord.where(ai_audio_job_id: job.id, sentence_position: first.position).update_all(text: " ")
    assert_nil AiMaterials::TranscriptRevisions.raw_text(job, first)
    AiAudioTranscriptWord.where(ai_audio_job_id: job.id).update_all(sentence_position: nil)
    assert_nil AiMaterials::TranscriptRevisions.raw_text(job, second)
  end

  test "文章生成モデルの補正結果は文章区間に当たる部分を返し、残っていない解析では返さない" do
    job = create_corrected_transcript!
    first, second = job.ai_audio_transcript_sentences.order(:position).to_a
    text = ->(sentence) { AiMaterials::TranscriptRevisions.text_model_text(job, sentence) }
    decide_proper_nouns!(job)
    assert_nil text.call(first)

    analysis = job.ai_audio_segments.sole.ai_audio_analysis
    analysis.update!(text_model_transcription: "次は信徳です。Next stationです。")
    assert_equal "次は信徳です。", text.call(first)
    assert_equal "Next stationです。", text.call(second)
    # 変更がなかった場合も、結果として残っていれば返す。
    analysis.update!(text_model_transcription: analysis.transcription)
    assert_equal "次は心得です。", text.call(first)
    # 意思決定モデルを使わなかった録音では、AI の初期出力と同じなので返さない。
    decide_proper_nouns!(job, decided: false)
    assert_nil text.call(first)
    decide_proper_nouns!(job)

    AiAudioTranscriptWord.where(ai_audio_job_id: job.id, position: 1).update_all(sentence_position: nil)
    assert_nil text.call(first)
    analysis.update!(text_model_transcription: "")
    assert_nil text.call(second)
  end

  test "補正前の文字起こしはシステム管理者の編集履歴にだけ含め、編集・復元の対象にしない" do
    job = create_corrected_transcript!
    job.ai_audio_segments.sole.ai_audio_analysis.update!(text_model_transcription: "次は信徳です。Next stopです。")
    decide_proper_nouns!(job)
    sentence = job.ai_audio_transcript_sentences.order(:position).first
    path = "/api/v1/organizations/#{@organization.id}/drive_items/#{job.source_id}/audio_transcripts/#{job.id}/sentences/#{sentence.id}/revisions"

    # 組織の管理者にも、取得・保存・競合のどの応答でも返さない。
    @membership.update!(role: :organization_admin)
    get path
    assert_response :ok
    refute response.parsed_body.fetch("data").key?("raw_text")
    refute response.parsed_body.fetch("data").key?("text_model_text")
    post path, params: { text: "次は新得に停まります。", base_revision: 0 }, as: :json
    assert_response :created
    refute response.parsed_body.fetch("data").key?("raw_text")
    post path, params: { text: "上書き", base_revision: 0 }, as: :json
    assert_response :conflict
    refute response.parsed_body.dig("error", "details", "current").key?("raw_text")

    @actor.update!(role: :system_admin)
    get path
    assert_response :ok
    data = response.parsed_body.fetch("data")
    assert_equal "次は心得です。", data["raw_text"]
    assert_equal "次は信徳です。", data["text_model_text"]
    assert_equal "次は新得です。", data.dig("original", "text")
    assert_equal [ 1 ], data["revisions"].pluck("number")
    post path, params: { text: "上書き", base_revision: 0 }, as: :json
    assert_response :conflict
    assert_equal "次は心得です。", response.parsed_body.dig("error", "details", "current", "raw_text")
    assert_equal "次は信徳です。", response.parsed_body.dig("error", "details", "current", "text_model_text")

    # リビジョン 0 は AI の初期出力（補正後）のままで、生出力には戻らない。
    post path, params: { restore_revision: 0, base_revision: 1 }, as: :json
    assert_response :created
    data = response.parsed_body.fetch("data")
    assert_equal [ "次は新得です。", 0 ], data["revisions"].last.values_at("text", "restored_from")
    assert_equal "次は心得です。", data["raw_text"]

    AiAudioTranscriptWord.where(ai_audio_job_id: job.id, sentence_position: sentence.position).update_all(text: "")
    get path
    assert_response :ok
    refute response.parsed_body.fetch("data").key?("raw_text")
  end

  test "システム管理者以外は従来どおり編集・復元でき、どの応答にも補正前の文字起こしが現れない" do
    job = create_corrected_transcript!
    job.ai_audio_segments.sole.ai_audio_analysis.update!(text_model_transcription: "次は信徳です。Next stopです。")
    sentence = job.ai_audio_transcript_sentences.order(:position).first
    path = "/api/v1/organizations/#{@organization.id}/drive_items/#{job.source_id}/audio_transcripts/#{job.id}/sentences/#{sentence.id}/revisions"
    assert_hidden = lambda do |state|
      assert_equal %w[head original revisions sentence_id], state.keys.sort
      refute_includes response.body, "心得"
      refute_includes response.body, "信徳"
    end

    %i[member organization_admin].each_with_index do |role, index|
      @actor.update!(role: role)
      @membership.update!(role: role)
      head = index * 2
      get path
      assert_response :ok, role.to_s
      assert_equal head, response.parsed_body.dig("data", "head")
      assert_hidden.call(response.parsed_body.fetch("data"))

      post path, params: { text: "修正#{index}", base_revision: head }, as: :json
      assert_response :created
      assert_equal "修正#{index}", response.parsed_body.dig("data", "revisions").last["text"]
      assert_hidden.call(response.parsed_body.fetch("data"))

      post path, params: { text: "上書き", base_revision: head }, as: :json
      assert_response :conflict
      assert_hidden.call(response.parsed_body.dig("error", "details", "current"))

      post path, params: { restore_revision: 0, base_revision: head + 1 }, as: :json
      assert_response :created
      assert_equal [ "次は新得です。", 0 ], response.parsed_body.dig("data", "revisions").last.values_at("text", "restored_from")
      assert_hidden.call(response.parsed_body.fetch("data"))
    end
  end

  test "システム管理者でなくなった利用者・所属を停止した利用者・他組織の利用者・未ログインには補正前の文字起こしを返さない" do
    job = create_corrected_transcript!
    sentence = job.ai_audio_transcript_sentences.order(:position).first
    path = "/api/v1/organizations/#{@organization.id}/drive_items/#{job.source_id}/audio_transcripts/#{job.id}/sentences/#{sentence.id}/revisions"

    @actor.update!(role: :system_admin)
    get path
    assert_equal "次は心得です。", response.parsed_body.dig("data", "raw_text")
    # 同じセッションのまま権限を外しても、次の応答から消える。
    @actor.update!(role: :member)
    get path
    assert_response :ok
    refute response.parsed_body.fetch("data").key?("raw_text")

    refused = lambda do |status|
      get path
      assert_response status
      refute_includes response.body, "心得"
      post path, params: { text: "修正", base_revision: 0 }, as: :json
      assert_response status
      refute_includes response.body, "心得"
    end
    @membership.update!(status: :suspended)
    refused.call(:not_found)
    reset!
    refused.call(:unauthorized)
    sign_in_with_magic_link(users(:two))
    refused.call(:not_found)
    assert_equal 0, AiAudioTranscriptRevision.count
  end

  test "区間のダウンロードを認可し余白と重複を統合して一回だけ取得する" do
    segment = create_analysis_segment!
    job = segment.ai_audio_job
    job.source.update!(file_hash: "a" * 64)
    job.update!(processing_options: { "naming_only" => true }, source_sha256: "a" * 64, source_duration_ms: 5000)
    segment.update!(drive_item: job.source, end_ms: 5000)
    analysis = segment.create_ai_audio_analysis!(source_sha256: "a" * 64, transcription_state: "succeeded", transcription: "一二",
      transcription_segments: [ { "start" => 0.2, "end" => 1.0, "text" => "一" }, { "start" => 2.0, "end" => 4.9, "text" => "二" } ])
    store_words!(analysis)
    path = "/api/v1/organizations/#{@organization.id}/drive_items/#{job.source_id}"
    ids = analysis.ai_audio_transcript_words.order(:position).ids
    post "#{path}/audio_transcripts/#{job.id}/exports", params: { span_ids: ids }, as: :json
    assert_response :created
    result = response.parsed_body.fetch("data")
    assert_equal 5000, result.fetch("duration_ms")
    token = result.fetch("token")
    assert_raises(AiMaterials::TranscriptExport::Invalid) { AiMaterials::TranscriptExport.claim!(token) }
    get "#{path}/audio_exports/#{token}/download"
    assert_response :ok
    assert_equal "/internal/audio-exports/#{token}", response.headers["X-Accel-Redirect"]
    assert_no_difference "DriveItem.count" do
      manifest = AiMaterials::TranscriptExport.claim!(token)
      assert_equal [ [ 0, 5000 ] ], manifest.fetch(:ranges)
    end
    assert_raises(ActiveRecord::RecordNotFound) { AiMaterials::TranscriptExport.claim!(token) }
    post "#{path}/audio_transcripts/#{job.id}/exports", params: { span_ids: [ -1 ] }, as: :json
    assert_response :unprocessable_entity
  end

  test "ページを越えるすべての素材区間を一度に返し、選んだ全区間を余白の重複なしに結合して音量の倍率とともに渡す" do
    segment = create_analysis_segment!
    job = segment.ai_audio_job
    job.source.update!(file_hash: "a" * 64)
    job.update!(processing_options: { "naming_only" => true }, source_sha256: "a" * 64, source_duration_ms: 300_000)
    segment.update!(drive_item: job.source, start_ms: 0, end_ms: 1000)
    # 1.5 秒おきの 1 秒の素材 150 件（2 ページ）と、文字起こしのない素材 1 件。
    segments = [ segment ] + 2.upto(150).map do |position|
      start_ms = (position - 1) * 1500
      job.ai_audio_segments.create!(drive_item: job.source, position: position, start_ms: start_ms, end_ms: start_ms + 1000)
    end
    job.ai_audio_segments.create!(drive_item: job.source, position: 151, start_ms: 290_000, end_ms: 291_000)
    segments.each do |item|
      analysis = item.create_ai_audio_analysis!(source_sha256: "a" * 64, transcription_state: "succeeded",
        transcription: "案内", transcription_segments: [ { "start" => 0.1, "end" => 0.9, "text" => "案内" } ])
      store_words!(analysis)
    end
    path = "/api/v1/organizations/#{@organization.id}/drive_items/#{job.source_id}"
    get "#{path}/audio_transcripts/#{job.id}/spans", params: { view: "material_ranges" }
    assert_response :ok
    materials = response.parsed_body.dig("data", "materials")
    assert_equal segments.map(&:id), materials.pluck("id")
    assert_equal({ "id" => segments.last.id, "start_ms" => 223_500, "end_ms" => 224_500, "downloadable" => true }, materials.last)

    # 1 秒の余白で隣どうしが重なる：全体が一続きの 1 区間になる。音量の倍率はそのまま渡す。
    post "#{path}/audio_transcripts/#{job.id}/exports", params: { span_ids: materials.pluck("id"), selection: "materials",
      before_ms: 1000, after_ms: 1000, gain_db: 12.5 }, as: :json
    assert_response :created
    token = response.parsed_body.dig("data", "token")
    assert_equal 225_500, response.parsed_body.dig("data", "duration_ms")
    get "#{path}/audio_exports/#{token}/download"
    assert_response :ok
    manifest = AiMaterials::TranscriptExport.claim!(token)
    assert_equal [ [ [ 0, 225_500 ] ], 150, 12.5 ], manifest.values_at(:ranges, :selected_count, :gain_db)

    # 余白なしでは区間ごと。選択を外した区間は含まない。倍率を省くと元の音量（0 dB）。
    chosen = materials.pluck("id") - [ segments[1].id ]
    post "#{path}/audio_transcripts/#{job.id}/exports", params: { span_ids: chosen, selection: "materials", before_ms: 0, after_ms: 0 }, as: :json
    token = response.parsed_body.dig("data", "token")
    get "#{path}/audio_exports/#{token}/download"
    manifest = AiMaterials::TranscriptExport.claim!(token)
    assert_equal 149, manifest[:ranges].size
    assert_equal [ [ 0, 1000 ], [ 3000, 4000 ] ], manifest[:ranges].first(2)
    assert_equal 0, manifest[:gain_db]

    # 最大振幅が目標より大きい録音では小さくする（負の倍率）。
    post "#{path}/audio_transcripts/#{job.id}/exports", params: { span_ids: chosen, selection: "materials", before_ms: 0, after_ms: 0,
      gain_db: -0.97 }, as: :json
    token = response.parsed_body.dig("data", "token")
    get "#{path}/audio_exports/#{token}/download"
    assert_equal(-0.97, AiMaterials::TranscriptExport.claim!(token)[:gain_db])

    # チャンネルの指定も生成側へそのまま渡す。省くと元の構成のまま。
    assert_equal %w[source both], manifest.values_at(:channel_output, :channel_use)
    export = { span_ids: chosen, selection: "materials", before_ms: 0, after_ms: 0 }
    [ %w[mono both], %w[mono left], %w[mono right], %w[stereo left], %w[stereo right] ].each do |output, use|
      post "#{path}/audio_transcripts/#{job.id}/exports", params: { **export, channel_output: output, channel_use: use }, as: :json
      assert_response :created
      token = response.parsed_body.dig("data", "token")
      get "#{path}/audio_exports/#{token}/download"
      assert_equal [ output, use ], AiMaterials::TranscriptExport.claim!(token).values_at(:channel_output, :channel_use)
    end
    [ %w[source left], %w[quad both], %w[mono center], [ nil, "both" ], [ "mono", 1 ] ].each do |output, use|
      post "#{path}/audio_transcripts/#{job.id}/exports", params: { **export, channel_output: output, channel_use: use }, as: :json
      assert_response :unprocessable_entity, [ output, use ].inspect
    end

    [ -30.5, 30.5, "12", nil ].each do |gain|
      post "#{path}/audio_transcripts/#{job.id}/exports", params: { span_ids: chosen, selection: "materials", before_ms: 0, after_ms: 0,
        gain_db: gain }, as: :json
      assert_response :unprocessable_entity, gain.inspect
    end
  end

  test "複数の既存素材を保存し直さず一括登録し、同じ送信IDでは重複させない" do
    audio = create_audio!(organization: @organization)
    second = create_audio!(organization: @organization)
    body = { source_ids: [ audio.id, second.id ], submission_id: SecureRandom.uuid }
    assert_no_difference "DriveItem.count" do
      assert_difference "AiAudioJob.count", 2 do
        post @path, params: body, as: :json
        assert_response :accepted
      end
      assert_no_difference "AiAudioJob.count" do
        post @path, params: body, as: :json
        assert_response :accepted
      end
    end
    assert_equal [ audio.id, second.id ].sort, response.parsed_body.fetch("data").pluck("source_id").sort
    get @path, params: { submission_id: body[:submission_id] }
    assert_response :ok
    assert_equal 2, response.parsed_body.fetch("data").length
    assert_equal wav, audio.absolute_storage_path.binread
  end

  test "音声整理は組織の設定を使い、分割完了時にクラウド文字起こしを予約する" do
    audio = create_audio!(organization: @organization)
    parent = @organization.drive_items.create!(name: "source folder", owner_user: @actor, item_type: :directory)
    audio.update!(parent: parent)
    body = { source_ids: [ audio.id ], submission_id: SecureRandom.uuid, organize: true }
    configure_ai!(@organization, {})
    post @path, params: body, as: :json
    assert_response :forbidden
    configure_ai!(@organization, AiMaterials::ProcessingOptions::DEFAULTS.merge("enabled" => true, "transcription" => "cloud", "gemini" => true))
    post @path, params: body, as: :json
    assert_response :accepted
    prepared_folder_id = response.parsed_body.fetch("data").sole.fetch("output_folder_id")
    assert_equal prepared_folder_id, audio.reload.parent_id
    worker = AiMaterials::WorkerJobs.new
    lease = worker.claim
    Tempfile.open([ "segment", ".mp3" ], binmode: true) do |mp3|
      mp3.write("ID3\x03\x00\x00\x00\x00\x00\x00".b)
      mp3.rewind
      worker.complete(job_id: lease[:id], token: lease[:lease_token], intervals: [ [ 0, 1000 ] ], files: [ { tempfile: mp3 } ])
    end
    job = AiAudioJob.find(lease[:id])
    segment = job.ai_audio_segments.first
    @saved_paths << segment.drive_item.absolute_storage_path
    assert_equal parent, job.output_folder.parent
    assert_equal job.output_folder, audio.reload.parent
    assert_equal prepared_folder_id, job.output_folder_id
    analysis = segment.ai_audio_analysis
    assert_equal "queued", analysis.transcription_state
    assert analysis.correction_requested
    assert_equal "reserved", analysis.ai_audio_analysis_usages.sole.state
    get "/api/v1/organizations/#{@organization.id}/drive_items/#{segment.drive_item_id}/ai_analysis"
    assert_response :ok
    assert_equal "queued", response.parsed_body.dig("data", "transcription_state")
  end

  test "一括文字起こしはプロバイダーを固定し、利用枠待ちの処理を先送りする" do
    AiSystemSetting.create!(audio_speed: 1.5)
    first = create_audio!(organization: @organization)
    second = create_audio!(organization: @organization)
    configure_ai!(@organization, AiMaterials::ProcessingOptions::DEFAULTS.merge("enabled" => true, "transcription" => "cloud"),
      provider: "gemini_transcribe")
    post @path, params: { source_ids: [ first.id, second.id ], submission_id: SecureRandom.uuid, organize: true }, as: :json
    assert_response :accepted
    jobs = response.parsed_body.fetch("data").map { |entry| AiAudioJob.find(entry.fetch("id")) }
    assert jobs.all?(&:batch_transcription?)
    configure_ai!(@organization, provider: "whisper")

    splitter = AiMaterials::WorkerJobs.new
    2.times do
      lease = splitter.claim
      Tempfile.open([ "segment", ".mp3" ], binmode: true) do |mp3|
        mp3.write("ID3\x03\x00\x00\x00\x00\x00\x00".b)
        mp3.rewind
        Tempfile.open([ "segment", ".mp3" ], binmode: true) do |second_mp3|
          second_mp3.write(mp3.read)
          [ mp3, second_mp3 ].each(&:rewind)
          splitter.complete(job_id: lease[:id], token: lease[:lease_token], intervals: [ [ 0, 1000 ], [ 1100, 1800 ] ],
            files: [ { tempfile: mp3 }, { tempfile: second_mp3 } ],
            transcription_batches: [ { "duration_ms" => 1700, "parts" => [
              { "start_ms" => 0, "end_ms" => 1000, "source_start_ms" => 0, "source_end_ms" => 1000 },
              { "start_ms" => 1000, "end_ms" => 1700, "source_start_ms" => 1100, "source_end_ms" => 1800 } ] } ])
        end
      end
      @saved_paths.concat(AiAudioJob.find(lease[:id]).ai_audio_segments.map { |segment| segment.drive_item.absolute_storage_path })
    end

    assert_nil AiMaterials::AnalysisWorker.new.claim, "Whisper must not claim these segments"
    scheduler = AiMaterials::BatchTranscription.new
    lease = scheduler.claim
    assert_equal 2, lease.fetch(:parts).size
    # The ranges of one recording lie back to back: no padding between materials.
    assert_equal 1700, lease.fetch(:duration_ms)
    assert_equal AiAudioJob.find(lease.fetch(:job_id)).source.absolute_storage_path.to_s, lease.fetch(:source_path)
    assert_equal 1.5, lease.fetch(:audio_speed)
    scheduler.permit(lease.fetch(:id), lease.fetch(:lease_token))
    retry_at = 10.minutes.from_now
    scheduler.fail(lease.fetch(:id), lease.fetch(:lease_token),
      { "quota" => true, "reason" => "gateway_transcribe_rpm", "retry_at" => retry_at.iso8601 })
    waiting = AiAudioTranscriptionBatch.find(lease.fetch(:id))
    assert_equal "quota_waiting", waiting.state
    assert_equal 0, waiting.attempts
    assert_in_delta retry_at.to_i, waiting.available_at.to_i, 1
    get "#{@path}/#{lease.fetch(:job_id)}"
    assert_response :ok
    assert response.parsed_body.dig("data", "analysis_waiting_for_quota")
    assert_equal({ "stages" => [ "transcription" ], "resumes_at" => waiting.available_at.utc.iso8601 },
      response.parsed_body.dig("data", "quota_wait"))
    refute response.parsed_body.fetch("data").key?("cloud_transcription_provider")

    # A new scheduler instance represents a different worker or a restart.
    scheduler = AiMaterials::BatchTranscription.new
    next_lease = scheduler.claim
    refute_equal lease.fetch(:id), next_lease.fetch(:id)
    scheduler.permit(next_lease.fetch(:id), next_lease.fetch(:lease_token))
    scheduler.fail(next_lease.fetch(:id), next_lease.fetch(:lease_token), {
      "retryable" => true, "retry_at" => 30.seconds.from_now.iso8601, "reason" => "provider_error", "failure_source" => "gemini",
      "gateway_status" => 502, "provider_status" => 500, "provider_rpc_status" => "INTERNAL"
    })
    details = AiAuditEvent.where(audio_job_id: next_lease.fetch(:job_id), event: "retry_scheduled").sole.details
    assert_equal [ "provider_error", "gemini", 502, 500, "INTERNAL" ],
      details.values_at("failure_code", "failure_source", "gateway_status", "provider_status", "provider_rpc_status")
    AiAudioTranscriptionBatch.find(next_lease.fetch(:id)).update!(available_at: Time.current)
    next_lease = scheduler.claim
    scheduler.permit(next_lease.fetch(:id), next_lease.fetch(:lease_token))
    result = go_result(next_lease, texts: [ "東京", nil ])
    scheduler.complete(next_lease.fetch(:id), next_lease.fetch(:lease_token), result.merge("request_count" => 1,
      "audio_speed" => 1.5, "speed_input_ms" => 1950, "speed_output_ms" => 1300))
    playback = AiAuditEvent.where(audio_job_id: next_lease.fetch(:job_id), event: "completed", operation: "transcription").last.details
    assert_equal [ 1.5, 1950, 1300, 33.3 ], playback.values_at("audio_speed", "speed_input_ms", "speed_output_ms", "speed_reduction_percent")
    assert_equal "completed", AiAudioTranscriptionBatch.find(next_lease.fetch(:id)).state
    assert_nil scheduler.claim
    completed = jobs.find { |job| job.id == next_lease.fetch(:job_id) }.ai_audio_segments.order(:position).map(&:ai_audio_analysis)
    assert_equal [ "東京", "" ], completed.map(&:transcription)
    assert completed.all? { |analysis| analysis.transcription_state == "succeeded" }
    assert_nil completed.first.result_json.fetch(:transcription_model)
  end

  test "処理中の同じ音声は再登録できる別の音声とは区別する" do
    first = create_audio!(organization: @organization)
    second = create_audio!(organization: @organization)
    post @path, params: { source_ids: [ first.id ], submission_id: SecureRandom.uuid, organize: true }, as: :json
    assert_response :accepted
    post @path, params: { source_ids: [ first.id ], submission_id: SecureRandom.uuid, organize: true }, as: :json
    assert_response :conflict
    post @path, params: { source_ids: [ second.id ], submission_id: SecureRandom.uuid, organize: true }, as: :json
    assert_response :accepted
  end

  def enqueue_two_part_batch!(scheduler)
    configure_ai!(@organization, { "enabled" => true, "transcription" => "cloud" })
    source = create_audio!(organization: @organization)
    source.update!(file_hash: Digest::SHA256.hexdigest(wav))
    job = AiAudioJob.create!(organization: @organization, organization_membership: @membership,
      source: source, submission_id: SecureRandom.uuid, state: "completed", cloud_transcription_provider: "gemini_transcribe",
      source_sha256: source.file_hash, processing_options: { "transcription" => "cloud", "gemini" => false })
    segments = [ [ 0, 2_000 ], [ 2_100, 4_700 ] ].map.with_index(1) do |(start_ms, end_ms), position|
      job.ai_audio_segments.create!(drive_item: source, position: position, start_ms: start_ms, end_ms: end_ms)
    end
    scheduler.enqueue!(job, segments, planned_batches(segments))
    [ job, segments ]
  end

  def enqueue_dispatch_batch!(scheduler, organization: @organization, membership: @membership, ranges: [ [ 0, 2_000 ] ])
    configure_ai!(organization, { "enabled" => true, "transcription" => "cloud" })
    source = create_audio!(organization: organization)
    source.update!(file_hash: Digest::SHA256.hexdigest(wav))
    job = AiAudioJob.create!(organization: organization, organization_membership: membership,
      source: source, submission_id: SecureRandom.uuid, state: "completed", cloud_transcription_provider: "gemini_transcribe",
      source_sha256: source.file_hash, processing_options: { "transcription" => "cloud", "gemini" => false })
    segments = ranges.map.with_index(1) do |(start_ms, end_ms), position|
      job.ai_audio_segments.create!(drive_item: source, position: position, start_ms: start_ms, end_ms: end_ms)
    end
    scheduler.enqueue!(job, segments, planned_batches(segments))
    job.ai_audio_transcription_batches.sole
  end

  def second_member!(organization)
    user = User.create!(email: "dispatch-#{SecureRandom.hex(4)}@example.test", password: SecureRandom.base58(24))
    OrganizationMembership.create!(user: user, organization: organization, role: "member", status: "active", joined_at: Time.current)
  end

  def internal_bulk(action, body)
    rack_app, = Rack::Builder.parse_file(Rails.root.join("config/ai_internal.ru").to_s)
    internal = Rack::Test::Session.new(Rack::MockSession.new(rack_app))
    internal.post("/internal/ai/v1/transcription_batches/#{action}", body.to_json, { "CONTENT_TYPE" => "application/json" })
    assert_equal 200, internal.last_response.status, internal.last_response.body
    JSON.parse(internal.last_response.body).fetch("data")
  end

  # The requests Go plans at the end of a split: the materials' recognition
  # ranges on the recording, touching ones joined, laid back to back.
  def planned_batches(segments, maximum: AiMaterials::BatchTranscription::MAXIMUM_MS)
    ranges = segments.sort_by(&:start_ms).flat_map do |segment|
      AiMaterials::RecognitionRanges.for(segment).map { |start_ms, end_ms| [ segment.start_ms + start_ms, segment.start_ms + end_ms ] }
    end
    ranges = ranges.each_with_object([]) { |range, merged| merged.any? && merged.last[1] == range[0] ? merged.last[1] = range[1] : merged << range.dup }
    # Go と同じく、元音声が 250ms 以上途切れる範囲どうしの間に、元の間隔（1秒まで）の無音を入れる。
    batches = [ { "duration_ms" => 0, "parts" => [] } ]
    ranges.each do |from, to|
      batch = batches.last
      gap = batch["parts"].any? ? from - batch["parts"].last["source_end_ms"] : 0
      gap = gap < 250 ? 0 : [ gap, 1_000 ].min
      if batch["parts"].any? && batch["duration_ms"] + gap + to - from > maximum
        batches << (batch = { "duration_ms" => 0, "parts" => [] })
        gap = 0
      end
      start = batch["duration_ms"] + gap
      batch["parts"] << { "start_ms" => start, "end_ms" => start + to - from, "source_start_ms" => from, "source_end_ms" => to }
      batch["duration_ms"] = start + to - from
    end
    batches.reject { |batch| batch["parts"].empty? }
  end

  # A Go result: one word timed 100..500 ms into each part (none where the
  # text is nil), restored to the source.
  def go_result(lease, texts: nil, model: nil)
    parts = lease[:parts] || lease["parts"]
    words = parts.each_with_index.filter_map do |part, index|
      text = texts ? texts[index] : "東京"
      next unless text

      start_ms = part.fetch("source_start_ms") + 100
      { "text" => text, "provider_start_ms" => part.fetch("start_ms") + 100, "provider_end_ms" => part.fetch("start_ms") + 500,
        "timing" => "timed", "start_ms" => start_ms, "end_ms" => start_ms + 400, "bound_start_ms" => start_ms, "bound_end_ms" => start_ms + 400 }
    end
    timeline = parts.map do |part|
      { "sent_start_ms" => part.fetch("start_ms"), "sent_end_ms" => part.fetch("end_ms"),
        "source_start_ms" => part.fetch("source_start_ms"), "source_end_ms" => part.fetch("source_end_ms") }
    end
    { "words" => words.each_with_index.map { |word, index| word.merge("index" => index) }, "timeline" => timeline,
      "request_ms" => parts.last.fetch("end_ms"), "provider_times" => "provider", "model" => model }.compact
  end

  def batch_result(lease)
    go_result(lease)
  end

  def store_words!(analysis)
    AiMaterials::TranscriptWords.store_material!(analysis)
    AiMaterials::TranscriptSentences.rebuild!(analysis.ai_audio_segment.ai_audio_job)
  end

  test "一括取得は持ち主ごとの件数を抑え、前回の送信から最も時間が経った組織とメンバーから貸し出す" do
    scheduler = AiMaterials::BatchTranscription.new
    own = 3.times.map { enqueue_dispatch_batch!(scheduler) }
    colleague = enqueue_dispatch_batch!(scheduler, membership: second_member!(@organization))
    other_organization = organizations(:two)
    other_membership = users(:two).active_membership_for(other_organization)
    other = enqueue_dispatch_batch!(scheduler, organization: other_organization, membership: other_membership)
    # The organization was served a minute ago; the other one never.
    AiAudioTranscriptionBatch.where(id: own.first.id).update_all(claimed_at: 1.minute.ago)

    leases = internal_bulk("lease", limit: 3, per_owner: 2)
    assert_equal [ other.id, colleague.id, own.first.id ], leases.pluck("id")
    assert_equal [ other_organization.id, @organization.id, @organization.id ], leases.pluck("organization_id")
    assert_equal [ other_membership.id, colleague.ai_audio_job.organization_membership_id, @membership.id ], leases.pluck("membership_id")
    assert(leases.all? { |lease| lease.fetch("attempt") == 1 && lease.fetch("source_path").present? && lease.fetch("exclusive") == false })
    assert_equal 3, AiAuditEvent.where(event: "claimed", audio_job_id: leases.pluck("job_id")).count

    # One owner never takes more than per_owner leases in one call.
    assert_equal [ own.second.id ], internal_bulk("lease", limit: 10, per_owner: 1).pluck("id")
    assert_equal [ own.third.id ], internal_bulk("lease", limit: 10, per_owner: 1).pluck("id")
    assert_empty internal_bulk("lease", limit: 10, per_owner: 1)
    assert_equal "running", own.second.reload.state

    fresh = 2.times.map { enqueue_dispatch_batch!(scheduler) }
    assert_equal fresh.map(&:id), scheduler.lease(limit: 5, per_owner: 5, order: "fifo").pluck(:id)
    assert_raises(AiMaterials::BatchTranscription::InvalidResult) { scheduler.lease(limit: 0, per_owner: 1) }
  end

  test "一括の許可確認は組織の配分を1回だけ確認し、配分が回復するバッチは待たせ、回復しないバッチだけを終了する" do
    scheduler = AiMaterials::BatchTranscription.new
    batches = 3.times.map { enqueue_dispatch_batch!(scheduler) }
    unleased = enqueue_dispatch_batch!(scheduler)
    leases = scheduler.lease(limit: 3, per_owner: 5).map(&:stringify_keys)
    # Two batches of 2 seconds fit; the third waits for the next UTC day.
    configure_ai!(@organization, cloud_audio_daily_ms: 4_500)
    answers = internal_bulk("permit", batches: leases.map { |lease| lease.slice("id", "lease_token") } +
      [ { "id" => unleased.id, "lease_token" => SecureRandom.uuid } ])
    assert_equal [ %w[permitted permitted deferred], "unavailable" ], [ answers.first(3).pluck("status"), answers.last.fetch("status") ]
    assert_equal (Time.current.utc.beginning_of_day + 1.day).iso8601, answers.third.fetch("retry_at")
    usages = AiAudioAnalysisUsage.where(organization: @organization, operation: "transcription")
    assert_equal 2, usages.count
    assert(usages.all? { |usage| usage.state == "reserved" && usage.admitted_at.present? })
    # The worker reports the wait, which keeps the attempt.
    scheduler.fail(leases.third["id"], leases.third["lease_token"], { "reason" => "analysis_limit", "quota" => true,
      "retryable" => true, "retry_at" => answers.third.fetch("retry_at") })
    assert_equal [ "quota_waiting", 0 ], batches.third.reload.slice(:state, :attempts).values

    # An allocation switched off never recovers: the batch is finished.
    configure_ai!(@organization, cloud_audio_daily_ms: 0)
    fresh = enqueue_dispatch_batch!(scheduler)
    refused = scheduler.lease(limit: 5, per_owner: 5).map(&:stringify_keys)
    assert_equal [ unleased.id, fresh.id ], refused.pluck("id")
    assert_equal %w[rejected rejected], scheduler.permit_all(refused.map { |lease| lease.slice("id", "lease_token") }).pluck(:status)
    assert_equal "failed", fresh.reload.state
    assert_equal "analysis_limit", AiAuditEvent.where(event: "failed", audio_job_id: fresh.ai_audio_job_id).sole.details.fetch("reason")
    configure_ai!(@organization, cloud_audio_daily_ms: 4_500)

    # Permitting again does not reserve twice.
    assert_equal %w[permitted permitted], internal_bulk("permit", batches: leases.first(2).map { |lease| lease.slice("id", "lease_token") }).pluck("status")
    assert_equal 2, usages.count
    assert_not_includes scheduler.lease(limit: 5, per_owner: 5).pluck(:id), batches.third.id
    assert_includes travel_to(Time.current.utc.beginning_of_day + 1.day + 1.second) { scheduler.lease(limit: 5, per_owner: 5).pluck(:id) }, batches.third.id
  end

  test "一括報告はバッチごとに保存し、利用枠待ちは回復時刻まで貸し出さず、返却は試行回数を使わない" do
    scheduler = AiMaterials::BatchTranscription.new
    batches = 3.times.map { enqueue_dispatch_batch!(scheduler) }
    leases = scheduler.lease(limit: 5, per_owner: 5).map(&:stringify_keys)
    scheduler.permit_all(leases.map { |lease| lease.slice("id", "lease_token") })
    retry_at = 1.minute.from_now
    dispatch = SecureRandom.uuid
    answers = internal_bulk("report", reports: [
      { "id" => leases[0]["id"], "lease_token" => leases[0]["lease_token"], "outcome" => "completed",
        "payload" => batch_result(leases[0]).merge("request_count" => 1, "dispatch_id" => dispatch, "dispatch_size" => 2) },
      { "id" => leases[1]["id"], "lease_token" => leases[1]["lease_token"], "outcome" => "failed",
        "payload" => { "reason" => "quota_rpm", "quota" => true, "retryable" => true, "retry_at" => retry_at.iso8601 } },
      { "id" => leases[2]["id"], "lease_token" => leases[2]["lease_token"], "outcome" => "released" },
      { "id" => leases[2]["id"], "lease_token" => leases[2]["lease_token"], "outcome" => "completed", "payload" => batch_result(leases[2]) }
    ])
    assert_equal %w[saved saved saved unavailable], answers.pluck("status")
    assert_equal %w[completed quota_waiting queued], batches.map { |batch| batch.reload.state }
    assert_equal [ 1, 0, 0 ], batches.map(&:attempts)
    completed = AiAuditEvent.where(event: "completed", audio_job_id: batches.first.ai_audio_job_id).sole.details
    assert_equal [ dispatch, 2, 1 ], completed.values_at("dispatch_id", "dispatch_size", "request_count")

    # The released batch is leased again at once; the waiting one only after recovery.
    assert_equal [ batches.third.id ], scheduler.lease(limit: 5, per_owner: 5).pluck(:id)
    travel_to retry_at + 1.second do
      again = scheduler.lease(limit: 5, per_owner: 5)
      assert_equal [ batches.second.id ], again.pluck(:id)
      assert_equal [ 1 ], again.pluck(:attempt)
    end
  end

  test "素材をまたぐ範囲の語は時刻か範囲で素材に帰属させ、決まらない語は帰属させずに文に残す" do
    scheduler = AiMaterials::BatchTranscription.new
    batch = enqueue_dispatch_batch!(scheduler, ranges: [ [ 0, 2_000 ], [ 2_000, 4_000 ] ])
    job = batch.ai_audio_job
    first, second = job.ai_audio_segments.order(:position).to_a
    # The touching materials are one range: the request is not cut at their boundary.
    assert_equal [ [ 0, 4000, 0, 4000 ] ], batch.parts.map { |part| part.values_at("start_ms", "end_ms", "source_start_ms", "source_end_ms") }
    assert_equal [ first.id, second.id ], batch.segment_ids
    lease = scheduler.claim
    scheduler.permit(lease.fetch(:id), lease.fetch(:lease_token))
    words = [
      { "index" => 0, "text" => "次は", "provider_start_ms" => 500, "provider_end_ms" => 500, "timing" => "timed",
        "start_ms" => 500, "end_ms" => 500, "bound_start_ms" => 500, "bound_end_ms" => 500 },
      { "index" => 1, "text" => "どちら", "timing" => "untimed", "bound_start_ms" => 1000, "bound_end_ms" => 3000 },
      { "index" => 2, "text" => "品川です。", "provider_start_ms" => 1200, "provider_end_ms" => 900, "timing" => "unordered",
        "bound_start_ms" => 3000, "bound_end_ms" => 4000 }
    ]
    scheduler.complete(lease.fetch(:id), lease.fetch(:lease_token), { "words" => words, "timeline" => [], "request_ms" => 4000, "request_count" => 1 })

    stored = job_words(job.id)
    assert_equal [ [ first.id, "time" ], [ nil, nil ], [ second.id, "bounds" ] ], stored.map { |word| [ word.ai_audio_segment_id, word.attribution ] }
    # A point in time stays a point; a contradicted time is kept as received, not as the word's time.
    assert_equal [ [ 500, 500 ], [ nil, nil ], [ nil, nil ] ], stored.map { |word| [ word.start_ms, word.end_ms ] }
    assert_equal [ 1200, 900 ], stored.third.values_at(:provider_start_ms, :provider_end_ms)
    assert_equal [ "次は", "どちら品川です。" ], [ first, second ].map { |segment| segment.ai_audio_analysis.reload.transcription }
    sentence = job.ai_audio_transcript_sentences.sole
    assert_equal [ "次はどちら品川です。", 500, 4000, false, 3 ], sentence.values_at(:text, :start_ms, :end_ms, :precise, :word_count)
  end

  test "文字起こしの終わっていない要求を挟む語は同じ文にしない" do
    scheduler = AiMaterials::BatchTranscription.new
    configure_ai!(@organization, { "enabled" => true, "transcription" => "cloud" })
    source = create_audio!(organization: @organization)
    job = AiAudioJob.create!(organization: @organization, organization_membership: @membership, source: source, submission_id: SecureRandom.uuid,
      state: "completed", cloud_transcription_provider: "gemini_transcribe", source_sha256: source.file_hash,
      processing_options: { "transcription" => "cloud", "gemini" => false })
    segments = [ [ 0, 2_000 ], [ 3_000, 5_000 ], [ 6_000, 8_000 ] ].map.with_index(1) do |(start_ms, end_ms), position|
      job.ai_audio_segments.create!(drive_item: source, position: position, start_ms: start_ms, end_ms: end_ms)
    end
    scheduler.enqueue!(job, segments, planned_batches(segments, maximum: 2_500))
    leases = 3.times.map { scheduler.claim }
    assert_equal [ 0, 3000, 6000 ], leases.map { |lease| lease.fetch(:parts).first.fetch("source_start_ms") }
    scheduler.complete(leases[0].fetch(:id), leases[0].fetch(:lease_token), go_result(leases[0], texts: [ "次は" ]))
    scheduler.complete(leases[2].fetch(:id), leases[2].fetch(:lease_token), go_result(leases[2], texts: [ "です。" ]))
    assert_equal [ [ "次は", "first" ], [ "です。", "gap" ] ], job.ai_audio_transcript_sentences.order(:position).pluck(:text, :start_basis)
    scheduler.complete(leases[1].fetch(:id), leases[1].fetch(:lease_token), go_result(leases[1], texts: [ "品川" ]))
    assert_equal [ "次は品川です。" ], job.ai_audio_transcript_sentences.pluck(:text)
  end

  test "以前のワーカーが送った exclusive と superseded は読み込んで残す（互換）" do
    scheduler = AiMaterials::BatchTranscription.new
    batch = enqueue_dispatch_batch!(scheduler)
    lease = scheduler.claim
    shared = { "gateway_request_id" => SecureRandom.uuid, "words" => [ { "text" => "一" } ], "unplaced" => [ { "text" => "どちら" } ] }
    scheduler.fail(lease.fetch(:id), lease.fetch(:lease_token), { "reason" => "provider_error", "retryable" => true,
      "retry_at" => 1.second.from_now.iso8601, "exclusive" => true, "superseded" => shared })
    batch.reload.update!(available_at: Time.current)
    assert batch.exclusive
    lease = scheduler.claim
    assert lease.fetch(:exclusive)
    scheduler.complete(lease.fetch(:id), lease.fetch(:lease_token), go_result(lease).merge("exclusive" => true))
    batch.reload
    assert batch.exclusive
    assert_equal [ shared ], batch.results.fetch("superseded")
    assert_equal "東京", job_words(batch.ai_audio_job_id).sole.text
  end

  test "元音声の範囲から外れた時刻や欠けた値の結果は語として保存せず、結果のまま残して自動では送り直さない" do
    scheduler = AiMaterials::BatchTranscription.new
    edits = [ ->(valid) { valid.merge("words" => [ valid["words"].sole.merge("start_ms" => 5_000) ]) },
      ->(valid) { valid.merge("words" => [ valid["words"].sole.merge("index" => 3) ]) },
      ->(valid) { valid.merge("words" => [ valid["words"].sole.merge("timing" => "estimated") ]) },
      ->(valid) { valid.merge("words" => [ valid["words"].sole.merge("bound_end_ms" => 50) ]) },
      ->(valid) { valid.merge("no_speech" => true) },
      ->(valid) { valid.except("request_ms") } ]
    edits.each do |edit|
      batch = enqueue_dispatch_batch!(scheduler)
      lease = scheduler.claim
      payload = edit.call(go_result(lease))
      report = { "id" => lease.fetch(:id), "lease_token" => lease.fetch(:lease_token), "outcome" => "completed", "payload" => payload }
      assert_equal "invalid", scheduler.report_all([ report ]).sole.fetch(:status), payload.inspect
      batch.reload
      assert_equal [ "failed", true ], [ batch.state, batch.retryable ], payload.inspect
      assert_equal payload, batch.results.fetch("rejected_result")
      assert_empty job_words(batch.ai_audio_job_id)
      assert_equal "invalid_result", AiAuditEvent.where(audio_job_id: batch.ai_audio_job_id, event: "failed").last.details.fetch("reason")
      # The worker saving the same outcome again finds the batch finished.
      assert_equal "unavailable", scheduler.report_all([ report ]).sole.fetch(:status)
      assert_nil scheduler.claim
    end
  end

  def provider_request(leases, response: nil, unusable: nil, unplaced: [])
    parts = leases.each_with_index.flat_map do |lease, index|
      lease.fetch("parts").map do |part|
        offset = index * 10_000
        { "batch" => index, "sent_start_ms" => part.fetch("start_ms") + offset, "sent_end_ms" => part.fetch("end_ms") + offset,
          "source_start_ms" => part.fetch("source_start_ms"), "source_end_ms" => part.fetch("source_end_ms") }
      end
    end
    { "leases" => leases.map { |lease| lease.slice("id", "lease_token") }, "dispatch_id" => SecureRandom.uuid,
      "gateway_request_id" => SecureRandom.uuid, "model" => "gemini-transcribe-1", "request_ms" => parts.last.fetch("sent_end_ms"),
      "parts" => parts, "response" => response, "unusable" => unusable, "unplaced" => unplaced }.compact
  end

  def answered(text = "東京")
    { "pieces" => [ { "text" => text, "start_ms" => 100, "end_ms" => 500 } ], "no_speech" => false, "provider_times" => "provider" }
  end

  test "結合した要求の答えは使う前に要求単位で1回だけ保存し、帰属の決まらない文字も要求に1回だけ持つ" do
    scheduler = AiMaterials::BatchTranscription.new
    first, second = 2.times.map { enqueue_dispatch_batch!(scheduler) }
    leases = internal_bulk("lease", limit: 2, per_owner: 2)
    assert_equal [ first.id, second.id ], leases.pluck("id")
    unplaced = [ { "text" => "どちら", "timing" => "untimed", "batches" => [ 0, 1 ] } ]
    saved = internal_bulk("requests", provider_request(leases, response: answered, unplaced: unplaced))

    request = AiAudioTranscriptionRequest.find(saved.fetch("id"))
    assert_equal [ "answered", [ first.id, second.id ], 2 ], [ request.outcome, request.batch_ids, request.parts.size ]
    assert_equal [ { "text" => "どちら", "timing" => "untimed", "batch_ids" => [ first.id, second.id ] } ], request.unplaced
    assert_equal [ request.id, request.id ], [ first.reload, second.reload ].map(&:ai_audio_transcription_request_id)

    leases.each do |lease|
      answer = scheduler.report_all([ { "id" => lease.fetch("id"), "lease_token" => lease.fetch("lease_token"), "outcome" => "completed",
        "payload" => go_result(lease.symbolize_keys).merge("transcription_request_id" => request.id) } ])
      assert_equal "saved", answer.sole.fetch(:status)
    end
    assert_equal [ "completed", "completed" ], [ first.reload, second.reload ].map(&:state)
    # The unplaced text is kept once, with the request: not stored as words of either batch.
    assert_equal [ "東京", "東京" ], AiAudioTranscriptWord.where(ai_audio_transcription_batch_id: [ first.id, second.id ]).pluck(:text)
  end

  test "答えを得た後に貸し出しが切れたバッチは保存した答えと一緒に貸し出し、許可だけのものと区別する" do
    scheduler = AiMaterials::BatchTranscription.new
    answered_batch, permitted_batch, leased_batch = 3.times.map { enqueue_dispatch_batch!(scheduler) }
    leases = internal_bulk("lease", limit: 3, per_owner: 3)
    assert(leases.none? { |lease| lease.key?("saved_response") })
    internal_bulk("permit", batches: leases.first(2).map { |lease| lease.slice("id", "lease_token") })
    assert_equal [ true, true, false ], [ answered_batch, permitted_batch, leased_batch ].map { |batch| batch.reload.permitted_at.present? }
    saved = internal_bulk("requests", provider_request(leases.first(1), response: answered("品川")))

    AiAudioTranscriptionBatch.where(id: leases.pluck("id")).update_all(lease_expires_at: 1.minute.ago)
    again = internal_bulk("lease", limit: 3, per_owner: 3).index_by { |lease| lease.fetch("id") }
    response = again.fetch(answered_batch.id).fetch("saved_response")
    assert_equal [ saved.fetch("id"), 0, 1, "品川" ], [ response.fetch("id"), response.fetch("position"), response.fetch("batch_count"),
      response.dig("response", "pieces", 0, "text") ]
    refute again.fetch(permitted_batch.id).key?("saved_response")
    refute again.fetch(leased_batch.id).key?("saved_response")
    claimed = AiAuditEvent.where(event: "claimed").order(:id).last(3).to_h { |event| [ event.details.fetch("batch_id"), event.details["expired_lease"] ] }
    assert_equal({ answered_batch.id => "answered", permitted_batch.id => "permitted", leased_batch.id => "leased" }, claimed)
    assert_nil permitted_batch.reload.permitted_at, "a new lease has not been permitted yet"

    # A person running a failed batch again gets the saved answer: nothing is sent.
    lease = again.fetch(answered_batch.id)
    scheduler.fail(lease.fetch("id"), lease.fetch("lease_token"), { "reason" => "invalid_saved_response", "retryable" => false })
    answered_batch.reload.update!(retryable: true)
    assert scheduler.retry(answered_batch.ai_audio_job)
    assert_equal saved.fetch("id"), internal_bulk("lease", limit: 3, per_owner: 3).sole.dig("saved_response", "id")
  end

  test "読めなかった答えは受け取ったまま要求に残し、失敗した各バッチがそれを指す" do
    scheduler = AiMaterials::BatchTranscription.new
    batches = 2.times.map { enqueue_dispatch_batch!(scheduler) }
    leases = internal_bulk("lease", limit: 2, per_owner: 2)
    unusable = { "provider_status" => 200, "failure_code" => "provider_incomplete_transcription", "body" => "{\"status\":\"completed\"}" }
    saved = internal_bulk("requests", provider_request(leases, unusable: unusable))
    leases.each do |lease|
      scheduler.fail(lease.fetch("id"), lease.fetch("lease_token"), { "reason" => "provider_incomplete_transcription", "retryable" => false,
        "provider_status" => 200, "transcription_request_id" => saved.fetch("id") })
    end
    request = AiAudioTranscriptionRequest.find(saved.fetch("id"))
    assert_equal [ "unusable", unusable ], [ request.outcome, request.unusable ]
    assert_equal [ [ "failed", false, request.id ] ] * 2, batches.map { |batch| batch.reload.values_at(:state, :retryable, :ai_audio_transcription_request_id) }
    # An unusable answer is not given back as a saved answer.
    assert_nil AiMaterials::TranscriptionRequests.saved_response(batches.first)
  end

  test "追跡用の情報は答えと一緒に残し、不正な項目があっても答えの保存を妨げない" do
    scheduler = AiMaterials::BatchTranscription.new
    enqueue_dispatch_batch!(scheduler)
    leases = internal_bulk("lease", limit: 1, per_owner: 1)
    exchange = { "sent_at" => "2026-12-28T00:00:00.5Z", "responded_at" => "昨日", "provider_status" => 200, "gateway_status" => "200",
      "provider_state" => "completed", "provider_request_id" => "p 1", "input_tokens" => 7, "validation" => { "detail" => "\u0000" }, "authorization" => "Bearer x" }
    saved = scheduler.record_request(provider_request(leases, response: answered).merge("exchange" => exchange))
    assert_equal({ "sent_at" => "2026-12-28T00:00:00.500Z", "provider_status" => 200, "provider_state" => "completed", "input_tokens" => 7 },
      AiAudioTranscriptionRequest.find(saved.fetch(:id)).exchange)
    # 項目を送らない古い Go からの要求。
    saved = scheduler.record_request(provider_request(leases, response: answered))
    assert_nil AiAudioTranscriptionRequest.find(saved.fetch(:id)).exchange
  end

  test "Rubyが先に保存できなかった答えは結果と一緒に受け取って保存する" do
    scheduler = AiMaterials::BatchTranscription.new
    first, second = 2.times.map { enqueue_dispatch_batch!(scheduler) }
    leases = internal_bulk("lease", limit: 2, per_owner: 2)
    carried = provider_request(leases, response: answered, unplaced: [ { "text" => "どちら", "batches" => [ 0, 1 ] } ])
    reports = leases.each_with_index.map do |lease, index|
      payload = go_result(lease.symbolize_keys)
      payload = payload.merge("provider_request" => carried) if index.zero?
      { "id" => lease.fetch("id"), "lease_token" => lease.fetch("lease_token"), "outcome" => "completed", "payload" => payload }
    end
    assert_equal [ "saved", "saved" ], scheduler.report_all(reports).pluck(:status)
    request = AiAudioTranscriptionRequest.sole
    assert_equal [ request.id, request.id ], [ first.reload, second.reload ].map(&:ai_audio_transcription_request_id)
    assert_equal 1, request.unplaced.size
  end

  test "途中で終わった応答は状態と加工の記録を応答と分けて残し、欠けたバッチだけを無音にせず失敗にする" do
    scheduler = AiMaterials::BatchTranscription.new
    partial = enqueue_dispatch_batch!(scheduler, ranges: [ [ 0, 2_000 ], [ 2_100, 4_700 ] ])
    missing = enqueue_dispatch_batch!(scheduler)
    leases = internal_bulk("lease", limit: 2, per_owner: 2)
    share = { "status" => "partial", "reasons" => [ "repetition" ], "missing" => [ { "start_ms" => 600, "end_ms" => 4_700 } ], "gaps" => [ 1 ] }
    lost = { "status" => "missing", "reasons" => [ "repetition", "provider_incomplete" ], "missing" => [ { "start_ms" => 0, "end_ms" => 2_000 } ] }
    response = answered.merge("provider_state" => "incomplete")
    pattern = %w[次は 終点 です]
    recovery = { "provider_state" => "incomplete", "pieces_before" => 91, "pieces_after" => 1, "batches" => [ share.merge("batch" => 0, "words" => 1), lost.merge("batch" => 1, "words" => 0) ],
      "repetitions" => [ { "first_index" => 1, "last_index" => 90, "pattern" => pattern, "repeats" => 30, "removed_words" => 90, "timed_words" => 90,
        "short_words" => 90, "reasons" => [ "short_words" ], "provider_start_ms" => 600, "provider_end_ms" => 690, "batches" => [ 0, 1 ] } ] }
    saved = internal_bulk("requests", provider_request(leases, response: response).merge("recovery" => recovery))

    request = AiAudioTranscriptionRequest.find(saved.fetch("id"))
    assert_equal response, request.response, "応答は加工しない"
    assert_equal [ [ partial.id, missing.id ], pattern ], request.recovery["repetitions"].sole.values_at("batch_ids", "pattern")
    assert_equal [ [ partial.id, "partial" ], [ missing.id, "missing" ] ], request.recovery["batches"].map { it.values_at("batch_id", "status") }

    # 答えを得た後に貸し出しが切れても、途中で終わった応答だと Go に伝わる。
    AiAudioTranscriptionBatch.where(id: leases.pluck("id")).update_all(lease_expires_at: 1.minute.ago)
    leases = internal_bulk("lease", limit: 2, per_owner: 2)
    assert_equal [ "incomplete" ] * 2, leases.map { it.dig("saved_response", "response", "provider_state") }

    result = go_result(leases.first.symbolize_keys, texts: [ "東京", nil ]).merge("recovery" => share)
    failure = { "reason" => "transcription_missing", "retryable" => false, "failure_source" => "gemini", "failure_class" => "provider_contract",
      "provider_status" => 200, "recovery" => lost }
    reports = [ [ "completed", result ], [ "failed", failure ] ].zip(leases).map do |(outcome, payload), lease|
      { "id" => lease.fetch("id"), "lease_token" => lease.fetch("lease_token"), "outcome" => outcome, "payload" => payload.merge("transcription_request_id" => request.id) }
    end
    assert_equal [ "saved", "saved" ], scheduler.report_all(reports).pluck(:status)

    assert_equal [ [ "completed", "partial" ], [ "failed", "missing" ] ], [ partial, missing ].map { |batch| [ batch.reload.state, batch.results.dig("recovery", "status") ] }
    assert_not missing.retryable
    assert_equal "failed", missing.ai_audio_job.ai_audio_segments.sole.ai_audio_analysis.transcription_state
    # 使える部分のあるファイルは後段へ進む。文が空の素材も、欠けていることが分かる。
    segments = partial.ai_audio_job.ai_audio_segments.order(:position).to_a
    assert_equal [ [ "succeeded", "東京" ], [ "succeeded", "" ] ], segments.map { it.ai_audio_analysis.values_at(:transcription_state, :transcription) }
    ranges = AiMaterials::TranscriptRecovery.missing_ranges(partial.ai_audio_job)
    assert_equal [ true, true ], segments.map { AiMaterials::TranscriptRecovery.missing?(it, ranges) }
    events = AiAuditEvent.where(audio_job_id: [ partial.ai_audio_job_id, missing.ai_audio_job_id ], event: %w[completed failed]).order(:id)
    assert_equal [ [ "partial", 4_100 ], [ "missing", 2_000 ] ], events.map { it.details.values_at("transcript_recovery", "transcript_missing_ms") }
    assert_nil scheduler.claim, "提供元へ送り直さない"
  end

  test "異常反復を除いた所の前後の語は1つの文につながない" do
    scheduler = AiMaterials::BatchTranscription.new
    texts = lambda do |recovery|
      batch = enqueue_dispatch_batch!(scheduler, ranges: [ [ 0, 2_000 ], [ 5_000, 8_000 ] ])
      lease = scheduler.claim
      payload = go_result(lease, texts: %w[黄色い線の 次の駅は]).merge(recovery).compact
      scheduler.complete(lease.fetch(:id), lease.fetch(:lease_token), payload)
      batch.ai_audio_job.ai_audio_transcript_sentences.order(:position).pluck(:text, :start_basis)
    end
    assert_equal [ [ "黄色い線の次の駅は", "first" ] ], texts.call({})
    assert_equal [ [ "黄色い線の", "first" ], [ "次の駅は", "gap" ] ], texts.call({ "recovery" => { "status" => "partial", "gaps" => [ 1 ] } })
  end

  test "要求の保存は存在しないバッチや別の組織のバッチを含めると受け付けない" do
    scheduler = AiMaterials::BatchTranscription.new
    enqueue_dispatch_batch!(scheduler)
    other = organizations(:two)
    enqueue_dispatch_batch!(scheduler, organization: other, membership: users(:two).active_membership_for(other))
    leases = internal_bulk("lease", limit: 2, per_owner: 1)
    assert_equal 2, leases.size
    assert_raises(AiMaterials::BatchTranscription::InvalidResult) { scheduler.record_request(provider_request(leases, response: answered)) }
    missing = provider_request(leases.first(1), response: answered).merge("leases" => [ { "id" => 0, "lease_token" => "x" } ])
    assert_raises(AiMaterials::BatchTranscription::InvalidResult) { scheduler.record_request(missing) }
    assert_equal 0, AiAudioTranscriptionRequest.count
  end

  test "Geminiが応答した後の不完全な結果は同じ音声を分割も再送もせずに終了する" do
    scheduler = AiMaterials::BatchTranscription.new
    job, = enqueue_two_part_batch!(scheduler)
    lease = scheduler.claim
    scheduler.fail(lease.fetch(:id), lease.fetch(:lease_token), {
      "reason" => "incomplete_transcription", "retryable" => false, "request_count" => 1
    })

    batch = job.ai_audio_transcription_batches.sole
    assert_equal [ "failed", false, 2 ], [ batch.state, batch.retryable, batch.parts.size ]
    assert_nil scheduler.claim
    refute AiAuditEvent.where(audio_job_id: job.id, event: "repacked").exists?
    get "#{@path}/#{job.id}"
    # The screen shows a transcription failure without a retry button.
    assert_equal [ false, nil ], response.parsed_body.fetch("data").values_at("transcription_retryable", "quota_wait")
    post "#{@path}/#{job.id}/retry_transcription"
    assert_response :conflict
  end

  test "一時的な失敗は作業側が指定した時刻にだけ再実行し、上限後は手動で同じ構成のまま再開できる" do
    scheduler = AiMaterials::BatchTranscription.new
    job, segments = enqueue_two_part_batch!(scheduler)
    batch = job.ai_audio_transcription_batches.sole

    AiMaterials::BatchTranscription::MAX_ATTEMPTS.times do |index|
      lease = scheduler.claim
      assert_equal batch.id, lease.fetch(:id)
      last = index == AiMaterials::BatchTranscription::MAX_ATTEMPTS - 1
      # The worker stops sending retry_at on its last attempt.
      scheduler.fail(lease.fetch(:id), lease.fetch(:lease_token), {
        "reason" => "provider_error", "retryable" => true, "failure_source" => "gemini", "provider_status" => 503,
        "request_count" => 1, **(last ? {} : { "retry_at" => 1.second.from_now.iso8601 })
      })
      batch.reload.update!(available_at: Time.current) unless last
    end
    assert_equal [ "failed", true ], [ batch.reload.state, batch.retryable ]
    assert_nil scheduler.claim

    post "#{@path}/#{job.id}/retry_transcription"
    assert_response :accepted
    batch.reload
    assert_equal [ "queued", 0, 2 ], [ batch.state, batch.attempts, batch.parts.size ]
    assert_equal [ batch.id ], job.ai_audio_transcription_batches.pluck(:id)

    lease = scheduler.claim
    scheduler.complete(lease.fetch(:id), lease.fetch(:lease_token), go_result(lease, model: "gemini-transcribe-2").merge("request_count" => 1))
    assert_equal [ "東京", "東京" ], segments.map { |segment| segment.ai_audio_analysis.reload.transcription }
    # The model the Gateway used is recorded, not the one the batch was planned for.
    assert_equal [ "gemini-transcribe-2" ], segments.map { |segment| segment.ai_audio_analysis.transcription_model }.uniq
    assert_equal "gemini-transcribe-2", AiAuditEvent.where(audio_job_id: job.id, event: "completed", operation: "transcription").last.details["model"]
  end

  test "retry_atのない再試行可能な失敗は自動では再実行しない" do
    scheduler = AiMaterials::BatchTranscription.new
    job, = enqueue_two_part_batch!(scheduler)
    lease = scheduler.claim
    scheduler.fail(lease.fetch(:id), lease.fetch(:lease_token), { "reason" => "provider_error", "retryable" => true })
    assert_equal [ "failed", true ], job.ai_audio_transcription_batches.sole.values_at(:state, :retryable)
    assert_nil scheduler.claim
  end

  test "推論前に割り当てを超えたバッチだけは指定された長さに一度組み直す" do
    scheduler = AiMaterials::BatchTranscription.new
    job, segments = enqueue_two_part_batch!(scheduler)
    lease = scheduler.claim
    # A replacement that leaves part of the audio out is not accepted.
    assert_raises(AiMaterials::BatchTranscription::InvalidResult) do
      scheduler.fail(lease.fetch(:id), lease.fetch(:lease_token), { "reason" => "gateway_batch_above_quota", "retryable" => false,
        "maximum_audio_ms" => 3_000, "replacement" => planned_batches(segments.first(1), maximum: 3_000) })
    end
    scheduler.fail(lease.fetch(:id), lease.fetch(:lease_token), {
      "reason" => "gateway_batch_above_quota", "retryable" => false, "maximum_audio_ms" => 3_000,
      "replacement" => planned_batches(segments, maximum: 3_000)
    })
    batches = job.ai_audio_transcription_batches.order(:position).to_a
    assert_equal [ 2_000, 2_600 ], batches.map(&:duration_ms)
    assert_equal [ 0, 2_100 ], batches.map { |item| item.parts.sole.fetch("source_start_ms") }
    assert_equal segments.map { |segment| [ segment.id ] }, batches.map(&:segment_ids)
    assert_equal [ 0, 0 ], batches.map(&:attempts)
  end

  test "元音声を格納してからブラウザ発話検出結果を待ち、同じフォルダで分割する" do
    audio = create_audio!(organization: @organization)
    original_name = audio.filename
    original_path = audio.absolute_storage_path
    audio.update!(file_hash: Digest::SHA256.hexdigest(wav))
    configure_ai!(@organization, { "enabled" => true, "detection" => "browser_vad" })
    body = { source_ids: [ audio.id ], submission_id: SecureRandom.uuid, organize: true }

    assert_difference "DriveItem.count", 1 do
      post @path, params: body, as: :json
      assert_response :accepted
    end
    job = response.parsed_body.fetch("data").sole
    assert job.fetch("browser_vad_pending")
    assert_equal job.fetch("output_folder_id"), audio.reload.parent_id
    assert_equal "000-#{original_name}", audio.filename
    assert_equal original_path, audio.absolute_storage_path
    assert_equal wav, original_path.binread
    worker = AiMaterials::WorkerJobs.new
    assert_nil worker.claim

    browser_vad_path = "#{@path}/#{job.fetch('id')}/complete_browser_vad"
    post browser_vad_path, params: { failed: true }, as: :json
    assert_response :accepted
    assert_equal "browser_vad_failed", response.parsed_body.dig("data", "error_code")
    assert_equal job.fetch("output_folder_id"), audio.reload.parent_id
    post "#{@path}/#{job.fetch('id')}/retry_split"
    assert_response :accepted
    assert response.parsed_body.dig("data", "browser_vad_pending")
    assert_nil worker.claim

    vad = { schema_version: 1, method: "browser", model: "silero-vad-legacy",
      duration_ms: 10, speech_ms: 0, segment_count: 0, segments: [], source_sha256: audio.file_hash }
    post browser_vad_path, params: { browser_vad: vad }, as: :json
    assert_response :accepted
    refute response.parsed_body.dig("data", "browser_vad_pending")
    lease = worker.claim
    assert_equal job.fetch("id"), lease.fetch(:id)
    assert_equal original_path.to_s, lease.fetch(:source_path)
    assert_no_difference "DriveItem.count" do
      worker.complete(job_id: lease[:id], token: lease[:lease_token], intervals: [], files: [])
    end
    assert_equal job.fetch("output_folder_id"), AiAudioJob.find(lease[:id]).output_folder_id
  end

  test "ドライブ統合型を閉じると直接呼び出しても登録せず、登録済みのジョブは読める" do
    source = create_audio!(organization: @organization)
    body = { source_ids: [ source.id ], submission_id: SecureRandom.uuid }
    post @path, params: body, as: :json
    assert_response :accepted

    @organization.ai_usage_policy.update!(drive_processing_enabled: false)
    assert_no_difference "AiAudioJob.count" do
      post @path, params: { source_ids: [ create_audio!(organization: @organization).id ], submission_id: SecureRandom.uuid }, as: :json
      assert_response :forbidden
    end
    get @path, params: { submission_id: body[:submission_id] }
    assert_response :ok
    assert_equal [ source.id ], response.parsed_body.fetch("data").pluck("source_id")
    get "/api/v1/organizations/#{@organization.id}/audio_preferences"
    assert_equal [ true, { "drive" => false, "batch" => false } ], response.parsed_body.fetch("data").values_at("enabled", "processing_modes")
  end

  test "別組織のIDや偽の音声が混ざる場合は一件も登録しない" do
    own = create_audio!(organization: @organization)
    foreign = create_audio!(organization: organizations(:two))
    fake = create_audio!(organization: @organization, content: "not audio")
    assert_no_difference "AiAudioJob.count" do
      post @path, params: { source_ids: [ own.id, foreign.id ], submission_id: SecureRandom.uuid }, as: :json
      assert_response :not_found
      post @path, params: { source_ids: [ own.id, fake.id ], submission_id: SecureRandom.uuid }, as: :json
      assert_response :unsupported_media_type
    end
  end

  test "処理開始前に権限が取り消されると素材のパスを渡さない" do
    audio = create_audio!(organization: @organization)
    post @path, params: { source_ids: [ audio.id ], submission_id: SecureRandom.uuid }, as: :json
    assert_response :accepted
    job = AiAudioJob.find(response.parsed_body.dig("data", 0, "id"))
    @organization.ai_usage_policy.update!(ai_enabled: false)
    assert_nil AiMaterials::WorkerJobs.new.claim
    assert_equal "failed", job.reload.state
    assert_equal "source_unavailable", job.error_code
  end

  test "Workerは元音声を変更せず保存先にMP3のDriveItemを登録する" do
    audio = create_audio!(organization: @organization)
    destination = @organization.drive_items.create!(name: "destination", owner_user: @actor, item_type: :directory)
    post @path, params: { source_ids: [ audio.id ], destination_id: destination.id, submission_id: SecureRandom.uuid }, as: :json
    assert_response :accepted
    worker = AiMaterials::WorkerJobs.new
    lease = worker.claim
    assert_equal audio.absolute_storage_path.to_s, lease[:source_path]
    Tempfile.open([ "segment", ".mp3" ], binmode: true) do |mp3|
      mp3.write("ID3\x03\x00\x00\x00\x00\x00\x00".b)
      mp3.flush
      rack_app, = Rack::Builder.parse_file(Rails.root.join("config/ai_internal.ru").to_s)
      internal = Rack::Test::Session.new(Rack::MockSession.new(rack_app))
      internal.header("X-AI-Lease", lease[:lease_token])
      assert_difference "DriveItem.count", 2 do
        internal.post("/internal/ai/v1/audio_jobs/#{lease[:id]}/complete", {
          intervals: "[[100,500]]", files: [ Rack::Test::UploadedFile.new(mp3.path, "audio/mpeg") ]
        })
        assert_equal 200, internal.last_response.status, internal.last_response.body
      end
    end
    job = AiAudioJob.find(lease[:id])
    segment = job.ai_audio_segments.first
    @saved_paths << segment.drive_item.absolute_storage_path
    assert_equal "completed", job.state
    assert_equal destination, job.output_folder.parent
    assert_equal "segment_001.mp3", segment.drive_item.filename
    assert_equal [ 100, 500 ], [ segment.start_ms, segment.end_ms ]
    assert_equal wav, audio.reload.absolute_storage_path.binread
    assert_nil audio.parent_id
  end

  test "ブラウザの結果を保存し、要約を重複予約せず専用監査に記録する" do
    segment = create_analysis_segment!
    item = segment.drive_item
    item.parent.children.create!(organization: @organization, owner_user: @actor, item_type: :file,
      name: "001_東京行き の案内", extension: "mp3", storage_key: "#{SecureRandom.uuid}.mp3")
    endpoint = "#{@path}/#{segment.ai_audio_job_id}/analyses"
    segments = [ { "start" => 0.1, "end" => 0.9, "text" => "次は東経です" } ]
    turbo_model = "onnx-community/whisper-large-v3-turbo"
    post endpoint, params: { operation: "browser_transcription", segment_id: segment.id, correct_transcription: true,
      schema_version: 1, model: turbo_model, transcription: "次は東経です",
      transcription_segments: segments, duration_ms: 1000, source_sha256: segment.drive_item.file_hash }, as: :json
    assert_response :accepted
    assert_equal "queued", response.parsed_body.dig("data", "summary_state")
    assert_equal "browser", response.parsed_body.dig("data", "transcription_method")
    assert_equal turbo_model, segment.ai_audio_analysis.transcription_model
    assert_no_difference "AiAudioAnalysisUsage.count" do
      post endpoint, params: { operation: "browser_transcription", segment_id: segment.id,
        schema_version: 1, model: "onnx-community/whisper-base", transcription: "次は東京です",
        duration_ms: 1000, source_sha256: "a" * 64 }, as: :json
      assert_response :unprocessable_content
    end
    assert_no_difference "AiAudioAnalysisUsage.count" do
      2.times do
        post endpoint, params: { operation: "summary", segment_id: segment.id }, as: :json
        assert_response :accepted
      end
    end
    worker = AiMaterials::AnalysisWorker.new
    job = worker.claim
    assert_equal "summary", job[:operation]
    assert_equal "次は東経です", job[:transcription]
    assert_equal segments, job[:segments]
    worker.permit(id: job[:id], token: job[:lease_token])
    worker.complete(id: job[:id], token: job[:lease_token], result: {
      # The model the Gateway chose from its pool, and a summary longer than
      # the old 4,000-character limit, are stored as answered.
      "summary" => "東京への案内" + "。" * 5000, "model" => "gemini-3.5-flash-lite", "filename_title" => "東京行き/の案内.mp3",
      "corrected_transcription" => "次は東京です。",
      "correction_status" => "applied", "estimated_cost_micro_usd" => 200_000
    })
    get endpoint
    assert_response :ok
    assert_equal "東京への案内" + "。" * 5000, response.parsed_body.dig("data", 0, "analysis", "summary", "summary")
    assert_equal "gemini-3.5-flash-lite", segment.ai_audio_analysis.reload.summary_model
    assert_equal "次は東京です。", response.parsed_body.dig("data", 0, "analysis", "corrected_transcription")
    assert_equal "次は東経です", response.parsed_body.dig("data", 0, "analysis", "transcription")
    assert_equal item.id, response.parsed_body.dig("data", 0, "drive_item_id")
    assert_equal "001_東京行き の案内 (2).mp3", item.reload.filename
    assert_equal "consumed", segment.ai_audio_analysis.ai_audio_analysis_usages.sole.state
    assert_equal 200_000, segment.ai_audio_analysis.ai_audio_analysis_usages.sole.estimated_cost_micro_usd
    events = AiAuditEvent.where(analysis_id: job[:id]).pluck(:event)
    assert_includes events, "saved"
    assert_includes events, "completed"
    refute AiAuditEvent.where(analysis_id: job[:id]).any? { |event| event.details.to_json.include?("東京") }
    assert_equal turbo_model, AiAuditEvent.find_by!(analysis_id: job[:id], event: "saved").details.fetch("model")
  end

  test "利用量制限が無効なポリシーは上限値を保持したまま拒否せず、利用実績は記録する" do
    policy = configure_ai!(@organization, summary_daily_requests: 1, summary_monthly_requests: 1)
    policy.update!(usage_limits_enabled: false)
    segments = 2.times.map do
      segment = create_analysis_segment!
      segment.create_ai_audio_analysis!(source_sha256: segment.drive_item.file_hash,
        transcription: "次は新宿です。", transcription_state: "succeeded", transcription_method: "browser")
      segment
    end
    segments.each do |segment|
      post "#{@path}/#{segment.ai_audio_job_id}/analyses", params: { operation: "summary", segment_id: segment.id }, as: :json
      assert_response :accepted
    end

    worker = AiMaterials::AnalysisWorker.new
    2.times do
      job = worker.claim
      worker.permit(id: job[:id], token: job[:lease_token])
    end
    assert_equal 2, AiAudioAnalysisUsage.where(organization: @organization, operation: "summary").count
    assert segments.none? { |segment| segment.ai_audio_analysis.reload.error_code == "quota_waiting" }
    assert_equal 1, policy.reload.summary_daily_requests
  end

  test "組織の配分を使い切った補正は失敗にせず回復時刻まで待ち、回復後に予約して実行する" do
    configure_ai!(@organization, summary_daily_requests: 1)
    first, second = 2.times.map do
      segment = create_analysis_segment!
      segment.create_ai_audio_analysis!(source_sha256: segment.drive_item.file_hash,
        transcription: "次は新宿です。", transcription_state: "succeeded", transcription_method: "browser")
      segment
    end
    post "#{@path}/#{first.ai_audio_job_id}/analyses", params: { operation: "summary", segment_id: first.id }, as: :json
    assert_response :accepted
    # Today's allocation is used up: the request is accepted and waits.
    post "#{@path}/#{second.ai_audio_job_id}/analyses", params: { operation: "summary", segment_id: second.id }, as: :json
    assert_response :accepted
    waiting = second.ai_audio_analysis.reload
    recovery = Time.current.utc.beginning_of_day + 1.day
    assert_equal [ "queued", "quota_waiting", recovery ], waiting.slice(:summary_state, :error_code, :available_at).values
    assert_empty waiting.ai_audio_analysis_usages
    log = AiAuditEvent.find_by!(analysis_id: waiting.id, event: "quota_waiting")
    assert_equal [ "analysis_limit", recovery.iso8601, "daily" ], log.details.values_at("reason", "retry_at", "limit_period")
    assert_equal({ "stages" => [ "naming" ], "resumes_at" => recovery.iso8601 }, second.ai_audio_job.send(:quota_wait).stringify_keys)

    worker = AiMaterials::AnalysisWorker.new
    assert_equal first.ai_audio_analysis.id, worker.claim.fetch(:id)
    assert_nil worker.claim, "a waiting analysis must not be claimed before its allocation recovers"

    travel_to recovery + 1.second do
      job = worker.claim
      assert_equal waiting.id, job.fetch(:id)
      worker.permit(id: job[:id], token: job[:lease_token])
      assert_equal %w[reserved], waiting.ai_audio_analysis_usages.pluck(:state)
    end
  end

  test "実行直前に配分が足りない補正は回復時刻を返し、ワーカーの報告で試行回数を使わずに待つ" do
    segment = create_analysis_segment!
    analysis = segment.create_ai_audio_analysis!(source_sha256: segment.drive_item.file_hash,
      transcription: "次は新宿です。", transcription_state: "succeeded", transcription_method: "browser")
    post "#{@path}/#{segment.ai_audio_job_id}/analyses", params: { operation: "summary", segment_id: segment.id }, as: :json
    assert_response :accepted
    usage = analysis.ai_audio_analysis_usages.sole
    worker = AiMaterials::AnalysisWorker.new
    job = worker.claim
    # The reservation is from yesterday and today's allocation is already used.
    usage.update_columns(created_at: 1.day.ago)
    configure_ai!(@organization, summary_daily_requests: 1)
    other = create_analysis_segment!
    other_analysis = other.create_ai_audio_analysis!(source_sha256: other.drive_item.file_hash,
      transcription: "原文", transcription_state: "succeeded", transcription_method: "browser")
    other_analysis.with_lock { AiMaterials::UsageBudget.new.reserve!(other_analysis, "summary") }

    rack_app, = Rack::Builder.parse_file(Rails.root.join("config/ai_internal.ru").to_s)
    internal = Rack::Test::Session.new(Rack::MockSession.new(rack_app))
    internal.header("X-AI-Lease", job.fetch(:lease_token))
    internal.post("/internal/ai/v1/analyses/#{analysis.id}/permit")
    recovery = (Time.current.utc.beginning_of_day + 1.day).iso8601
    assert_equal 429, internal.last_response.status
    assert_equal({ "error" => "analysis_limit", "retry_at" => recovery }, JSON.parse(internal.last_response.body))
    internal.post("/internal/ai/v1/analyses/#{analysis.id}/fail", {
      dispatched: false, failure: { failure_source: "mitsubachi", failure_code: "analysis_limit", quota_wait: true, retry_at: recovery }
    }.to_json, { "CONTENT_TYPE" => "application/json" })
    assert_equal 200, internal.last_response.status
    assert_equal [ "queued", "quota_waiting", Time.iso8601(recovery) ], analysis.reload.slice(:summary_state, :error_code, :available_at).values
    assert_equal "reserved", usage.reload.state

    # An allocation an administrator switched off still fails at once.
    configure_ai!(@organization, summary_daily_requests: 0)
    zero = create_analysis_segment!
    zero.create_ai_audio_analysis!(source_sha256: zero.drive_item.file_hash,
      transcription: "原文", transcription_state: "succeeded", transcription_method: "browser")
    post "#{@path}/#{zero.ai_audio_job_id}/analyses", params: { operation: "summary", segment_id: zero.id }, as: :json
    assert_response :too_many_requests
  end

  test "Workers AIの原文を保存した後も鉄道補正を自動予約する" do
    segment = create_analysis_segment!
    segment.ai_audio_job.update!(split_limits: AiMaterials::Limits.current_split_limits.merge("audio_speed" => 1.25))
    path = segment.drive_item.absolute_storage_path
    FileUtils.mkdir_p(path.dirname)
    path.binwrite("ID3\x03\x00\x00\x00\x00\x00\x00".b)
    @saved_paths << path
    post "#{@path}/#{segment.ai_audio_job_id}/analyses", params: {
      operation: "transcription", segment_id: segment.id, correct_transcription: true
    }, as: :json
    assert_response :accepted
    worker = AiMaterials::AnalysisWorker.new
    transcription_job = worker.claim
    assert_equal "transcription", transcription_job[:operation]
    assert_equal 1.25, transcription_job[:audio_speed]
    segments = [ { "start" => 0, "end" => 0.8, "text" => "新宿行きです。" } ]
    worker.complete(id: transcription_job[:id], token: transcription_job[:lease_token], result: {
      "transcription" => "新宿行きです。", "model" => "mock", "audio_ms" => 800, "request_count" => 1,
      "audio_speed" => 1.25, "speed_input_ms" => 1000, "speed_output_ms" => 800, "segments" => segments
    })

    playback = AiAuditEvent.where(analysis_id: transcription_job[:id], event: "completed", operation: "transcription").last.details
    assert_equal [ 1.25, 1000, 800, 20.0 ], playback.values_at("audio_speed", "speed_input_ms", "speed_output_ms", "speed_reduction_percent")
    summary_job = worker.claim
    assert_equal "summary", summary_job[:operation]
    assert_equal "新宿行きです。", summary_job[:transcription]
    assert_equal segments, summary_job[:segments]
  end

  test "UTC日付をまたいだ予約は初回推論前に新しい日次枠を確認する" do
    configure_ai!(@organization, summary_daily_requests: 1)
    segment = create_analysis_segment!
    analysis = segment.create_ai_audio_analysis!(source_sha256: segment.drive_item.file_hash,
      transcription: "原文", transcription_state: "succeeded", transcription_method: "browser")
    old = nil
    today = Time.utc(2026, 12, 10, 0, 1)
    budget = AiMaterials::UsageBudget.new
    travel_to(today - 2.minutes) { analysis.with_lock { old = budget.reserve!(analysis, "summary") } }
    other = create_analysis_segment!
    other_analysis = other.create_ai_audio_analysis!(source_sha256: other.drive_item.file_hash,
      transcription: "原文", transcription_state: "succeeded", transcription_method: "browser")
    travel_to(today) do
      # 同じ素材の予約は二重に作らず、残っている予約を返す。
      assert_equal old, analysis.with_lock { budget.reserve!(analysis, "summary") }
      current = other_analysis.with_lock { budget.reserve!(other_analysis, "summary") }
      assert_raises(AiMaterials::UsageBudget::Limit) { analysis.with_lock { budget.admit!(old) } }
      assert_nil old.reload.admitted_at
      current.update!(state: "released")
      analysis.with_lock { budget.admit!(old) }
      assert_equal today, old.reload.admitted_at
      assert_raises(AiMaterials::UsageBudget::Limit) { other_analysis.with_lock { budget.reserve!(other_analysis, "summary") } }
    end

    travel_to(today + 1.day) do
      analysis.with_lock { budget.admit!(old.reload) }
      assert_equal today, old.reload.admitted_at
    end
  end

  test "利用枠の待機は失敗にせず、回復時刻まで再取得しない" do
    segment = create_analysis_segment!
    segment.create_ai_audio_analysis!(source_sha256: segment.drive_item.file_hash,
      transcription: "次は新宿です。", transcription_state: "succeeded", transcription_method: "browser")
    post "#{@path}/#{segment.ai_audio_job_id}/analyses", params: { operation: "summary", segment_id: segment.id }, as: :json
    assert_response :accepted
    worker = AiMaterials::AnalysisWorker.new
    claim_at = Time.current

    [ { "failure_source" => "gateway", "failure_code" => "quota_rpd", "gateway_status" => 429 },
      { "failure_source" => "gemini", "failure_code" => "provider_quota_exhausted", "provider_status" => 429, "gateway_status" => 429 }
    ].each_with_index do |failure, index|
      travel_to(claim_at) do
        job = worker.claim
        assert job, "the analysis must be claimable again after its quota recovered (#{index})"
        retry_at = (Time.current + 3.hours).change(usec: 0)
        worker.fail(id: job[:id], token: job[:lease_token], dispatched: index == 1,
          failure: failure.merge("quota_wait" => true, "retry_at" => retry_at.utc.iso8601))
        analysis = segment.ai_audio_analysis.reload
        assert_equal [ "queued", "quota_waiting", retry_at ],
          [ analysis.summary_state, analysis.error_code, analysis.available_at ]
        assert_equal "reserved", analysis.ai_audio_analysis_usages.sole.state
        assert_nil worker.claim, "a waiting analysis must not be claimed before it recovers"
        assert_equal "quota_waiting", AiAuditEvent.where(analysis_id: analysis.id).order(:id).last.event
        get "#{@path}/#{segment.ai_audio_job_id}"
        assert_equal({ "stages" => [ "naming" ], "resumes_at" => retry_at.utc.iso8601 }, response.parsed_body.dig("data", "quota_wait"))
        claim_at = retry_at + 1.minute
      end
    end

    # A wait longer than the queue timeout does not end the analysis.
    travel_to(claim_at + 20.minutes) do
      worker.send(:expire_stale!)
      assert_equal "queued", segment.ai_audio_analysis.reload.summary_state
      job = worker.claim
      assert_equal "summary", job[:operation]
      worker.complete(id: job[:id], token: job[:lease_token], result: {
        "summary" => "新宿駅の案内", "model" => "mock"
      })
      analysis = segment.ai_audio_analysis.reload
      assert_equal [ "succeeded", nil, nil ], [ analysis.summary_state, analysis.error_code, analysis.available_at ]
    end
  end

  test "プロバイダーが答えた後に失敗した解析は、答えを残して自動では送り直さない" do
    segment = create_analysis_segment!
    segment.create_ai_audio_analysis!(source_sha256: segment.drive_item.file_hash,
      transcription: "次は新宿です。", transcription_state: "succeeded", transcription_method: "browser")
    post "#{@path}/#{segment.ai_audio_job_id}/analyses", params: { operation: "summary", segment_id: segment.id }, as: :json
    worker = AiMaterials::AnalysisWorker.new
    job = worker.claim
    rejected = { "summary" => "", "model" => "mock" }
    worker.fail(id: job[:id], token: job[:lease_token], dispatched: true, failure: {
      "failure_source" => "mitsubachi", "failure_code" => "save_failed", "result" => rejected
    })
    analysis = segment.ai_audio_analysis.reload
    assert_equal [ "failed", rejected, "save_failed" ],
      [ analysis.summary_state, analysis.retained_response.fetch("result"), analysis.retained_response.fetch("failure_code") ]
    assert_nil worker.claim

    other = create_analysis_segment!
    other.create_ai_audio_analysis!(source_sha256: other.drive_item.file_hash,
      transcription: "次は新宿です。", transcription_state: "succeeded", transcription_method: "browser")
    post "#{@path}/#{other.ai_audio_job_id}/analyses", params: { operation: "summary", segment_id: other.id }, as: :json
    job = worker.claim
    worker.fail(id: job[:id], token: job[:lease_token], dispatched: true, failure: {
      "failure_source" => "gemini", "failure_code" => "provider_invalid_json", "failure_class" => "provider_contract",
      "provider_status" => 200, "gateway_status" => 422, "provider_response" => "not json"
    })
    analysis = other.ai_audio_analysis.reload
    assert_equal [ "failed", "not json" ], [ analysis.summary_state, analysis.retained_response.fetch("provider_response") ]
    assert_nil worker.claim
  end

  test "利用枠待ちの前に答えを得た要求の分は残し、回復後は続きから送る" do
    segment = create_analysis_segment!
    path = segment.drive_item.absolute_storage_path
    FileUtils.mkdir_p(path.dirname)
    path.binwrite("ID3\x03\x00\x00\x00\x00\x00\x00".b)
    @saved_paths << path
    post "#{@path}/#{segment.ai_audio_job_id}/analyses", params: { operation: "transcription", segment_id: segment.id }, as: :json
    assert_response :accepted
    worker = AiMaterials::AnalysisWorker.new
    job = worker.claim
    assert_nil job[:partial_result]
    partial = { "transcription" => "前半", "request_count" => 1, "chunks" => 2, "chunks_done" => 1, "model" => "whisper" }
    worker.fail(id: job[:id], token: job[:lease_token], dispatched: true, failure: {
      "failure_source" => "gateway", "failure_code" => "quota_rpd", "gateway_status" => 429, "quota_wait" => true,
      "retry_at" => 1.minute.from_now.utc.iso8601, "result" => partial
    })
    analysis = segment.ai_audio_analysis.reload
    assert_equal [ "queued", true ], [ analysis.transcription_state, analysis.retained_response.fetch("partial") ]
    travel 2.minutes do
      job = worker.claim
      assert_equal partial, job[:partial_result]
      worker.complete(id: job[:id], token: job[:lease_token], result: {
        "transcription" => "前半\n後半", "model" => "mock", "audio_ms" => 800, "request_count" => 1, "chunks" => 2, "chunks_done" => 2
      })
      assert_equal [ "succeeded", nil ], segment.ai_audio_analysis.reload.values_at(:transcription_state, :retained_response)
    end
  end

  test "回復しない利用枠や回復時刻のない報告は待機にしない" do
    segment = create_analysis_segment!
    segment.create_ai_audio_analysis!(source_sha256: segment.drive_item.file_hash,
      transcription: "次は新宿です。", transcription_state: "succeeded", transcription_method: "browser")
    post "#{@path}/#{segment.ai_audio_job_id}/analyses", params: { operation: "summary", segment_id: segment.id }, as: :json
    worker = AiMaterials::AnalysisWorker.new
    job = worker.claim
    worker.fail(id: job[:id], token: job[:lease_token], dispatched: true, failure: {
      "failure_source" => "gemini", "failure_code" => "provider_quota_disabled", "provider_status" => 429,
      "gateway_status" => 422, "quota_wait" => true, "retry_at" => 1.hour.from_now.utc.iso8601
    })
    analysis = segment.ai_audio_analysis.reload
    assert_equal [ "failed", "analysis_failed" ], [ analysis.summary_state, analysis.error_code ]
    assert_equal "usage_rejected", AiAuditEvent.where(analysis_id: analysis.id).order(:id).last.event
  end

  test "提供元の制限を組織の使用量制限と区別して監査に記録する" do
    segment = create_analysis_segment!
    segment.create_ai_audio_analysis!(source_sha256: segment.drive_item.file_hash,
      transcription: "次は新宿です。", transcription_state: "succeeded", transcription_method: "browser")
    post "#{@path}/#{segment.ai_audio_job_id}/analyses", params: { operation: "summary", segment_id: segment.id }, as: :json
    assert_response :accepted

    worker = AiMaterials::AnalysisWorker.new
    job = worker.claim
    provider_post = { "destination" => "https://generativelanguage.googleapis.com/v1beta/models/test:generateContent",
      "sent_at" => "2026-12-06T00:00:00Z", "status" => 429, "gateway_request_id" => "request-id",
      "body" => { "contents" => [ { "parts" => [ { "text" => "テスト用の原文" } ] } ] } }
    worker.fail(id: job[:id], token: job[:lease_token], dispatched: true, failure: {
      "failure_source" => "gemini", "failure_code" => "provider_limit", "provider_status" => 429,
      "gateway_status" => 502, "error_body" => "private provider response", "provider_posts" => [ provider_post ]
    })
    event = AiAuditEvent.find_by!(analysis_id: job[:id], event: "usage_rejected")
    assert_equal "gemini", event.details.fetch("failure_source")
    assert_equal 429, event.details.fetch("provider_status")
    assert_not event.details.key?("limit_scope")
    assert_not event.details.key?("error_body")
    assert_equal [ provider_post ], event.provider_posts
  end

  [
    [ "最初のリクエストで認証拒否", false, 401, "released" ],
    [ "一部のチャンクを処理した後で認証拒否", true, 403, "unknown" ],
    [ "推論実行の有無が不明な認証拒否", nil, 503, "unknown" ]
  ].each do |description, dispatched, status, usage_state|
    test "#{description}の利用枠とHTTPステータスを内部APIから監査に記録する" do
      segment = create_analysis_segment!
      path = segment.drive_item.absolute_storage_path
      FileUtils.mkdir_p(path.dirname)
      path.binwrite("ID3\x03\x00\x00\x00\x00\x00\x00".b)
      @saved_paths << path
      post "#{@path}/#{segment.ai_audio_job_id}/analyses", params: {
        operation: "transcription", segment_id: segment.id
      }, as: :json
      assert_response :accepted

      rack_app, = Rack::Builder.parse_file(Rails.root.join("config/ai_internal.ru").to_s)
      internal = Rack::Test::Session.new(Rack::MockSession.new(rack_app))
      internal.post("/internal/ai/v1/analyses/claim")
      assert_equal 200, internal.last_response.status
      job = JSON.parse(internal.last_response.body).fetch("data")
      analysis = AiAudioAnalysis.find(job.fetch("id"))
      usage = analysis.ai_audio_analysis_usages.sole
      assert_equal "reserved", usage.state

      internal.header("X-AI-Lease", job.fetch("lease_token"))
      internal.post("/internal/ai/v1/analyses/#{analysis.id}/permit")
      assert_equal 200, internal.last_response.status
      internal.post("/internal/ai/v1/analyses/#{analysis.id}/fail", {
        dispatched: dispatched,
        failure: { failure_source: "gateway", failure_code: "gateway_authentication_failed",
                   gateway_status: status, authorization: "Bearer fixture", error_body: "fixture message" }
      }.to_json, { "CONTENT_TYPE" => "application/json" })
      assert_equal 200, internal.last_response.status, internal.last_response.body

      assert_equal "failed", analysis.reload.transcription_state
      assert_equal usage_state, usage.reload.state
      # 送ったかどうかは状態に残し、テナントの利用量にはどちらも数えない。
      assert_not AiAudioAnalysisUsage.counted.exists?(usage.id)
      event = AiAuditEvent.find_by!(analysis_id: analysis.id, event: "failed")
      assert_equal "gateway", event.details.fetch("failure_source")
      assert_equal "gateway_authentication_failed", event.details.fetch("failure_code")
      assert_equal status, event.details.fetch("gateway_status")
      assert_equal usage_state, event.details.fetch("usage_state")
      assert_not event.details.key?("authorization")
      assert_not event.details.key?("error_body")
    end
  end

  %w[gateway_settings_unavailable meter_unavailable inference_paused].each do |failure_code|
    test "Gatewayの運用障害 #{failure_code} を監査に保持する" do
      segment = create_analysis_segment!
      segment.create_ai_audio_analysis!(source_sha256: segment.drive_item.file_hash,
        transcription: "原文", transcription_state: "succeeded", transcription_method: "browser")
      post "#{@path}/#{segment.ai_audio_job_id}/analyses", params: { operation: "summary", segment_id: segment.id }, as: :json
      assert_response :accepted
      worker = AiMaterials::AnalysisWorker.new
      job = worker.claim
      worker.fail(id: job[:id], token: job[:lease_token], dispatched: true, failure: {
        "failure_source" => "gateway", "failure_code" => failure_code, "gateway_status" => 503
      })
      details = AiAuditEvent.find_by!(analysis_id: job[:id], event: "failed").details
      assert_equal failure_code, details.fetch("failure_code")
      assert_equal 503, details.fetch("gateway_status")
    end
  end

  test "開発用Gatewayの上限値と拒否理由をシステム監査に表示する" do
    @membership.update!(role: :organization_admin)
    segment = create_analysis_segment!
    segment.create_ai_audio_analysis!(source_sha256: segment.drive_item.file_hash,
      transcription: "テスト原文", transcription_state: "succeeded", transcription_method: "browser")
    post "#{@path}/#{segment.ai_audio_job_id}/analyses", params: { operation: "summary", segment_id: segment.id }, as: :json
    assert_response :accepted

    worker = AiMaterials::AnalysisWorker.new
    job = worker.claim
    worker.fail(id: job[:id], token: job[:lease_token], dispatched: true, failure: {
      "failure_source" => "gateway", "failure_code" => "development_limit",
      "gateway_status" => 429, "limit_maximum" => 20, "limit_used" => 20
    })
    entry = AiAuditEvent.find_by!(analysis_id: job[:id], event: "usage_rejected")
    assert_equal 20, entry.details.fetch("limit_used")
    @actor.update!(role: :system_admin)
    get "/api/v1/system_admin/ai_audit_events", params: { event: "usage_rejected" }
    assert_response :ok
    details = response.parsed_body.fetch("data").sole.fetch("details")
    assert_equal "development_limit", details.fetch("failure_code")
    assert_equal "process", details.fetch("limit_period")
    assert_equal 20, details.fetch("limit_maximum")
    assert_equal 20, details.fetch("limit_used")
  end

  test "AIの命名前に手動で変更された素材名を保持する" do
    segment = create_analysis_segment!
    item = segment.drive_item
    travel 1.second do
      item.update!(name: "手動で指定した名前")
      item.update!(name: "segment_001")
    end
    item.with_lock { refute AiMaterials::SegmentFilename.apply(item, segment, "行先の案内") }
    assert_equal "segment_001.mp3", item.reload.filename
  end

  test "異常なブラウザ文字起こしを保存せず、保存済みの異常結果もGeminiに送らない" do
    segment = create_analysis_segment!
    endpoint = "#{@path}/#{segment.ai_audio_job_id}/analyses"
    broken = "Washreu의 fest Bom safer par españ。" * 5
    payload = { operation: "browser_transcription", segment_id: segment.id,
      schema_version: 1, model: "onnx-community/whisper-base", transcription: broken,
      duration_ms: 1000, source_sha256: segment.drive_item.file_hash }

    assert_no_difference "AiAudioAnalysis.count" do
      post endpoint, params: payload, as: :json
      assert_response :unprocessable_content
      post endpoint, params: payload.merge(model: "unknown", transcription: "次は東京です。"), as: :json
      assert_response :unprocessable_content
    end

    post endpoint, params: payload.merge(transcription: "次は東京です。", language: "ja"), as: :json
    assert_response :ok
    assert_equal "ja", response.parsed_body.dig("data", "language")
    post endpoint, params: { operation: "summary", segment_id: segment.id }, as: :json
    assert_response :accepted
    analysis = segment.ai_audio_analysis
    analysis.update!(transcription: broken)

    get endpoint
    assert_equal true, response.parsed_body.dig("data", 0, "analysis", "transcription_invalid")
    assert_nil response.parsed_body.dig("data", 0, "analysis", "transcription")
    assert_no_difference "AiAudioAnalysisUsage.count" do
      post endpoint, params: { operation: "summary", segment_id: segment.id }, as: :json
      assert_response :unprocessable_content
    end
    assert_nil AiMaterials::AnalysisWorker.new.claim
    assert_equal "released", analysis.ai_audio_analysis_usages.sole.state
    assert_equal "invalid_transcript", analysis.reload.error_code
    assert_equal "segment_001.mp3", segment.drive_item.reload.filename
  end

  test "外部POSTの本文はシステム管理者の監査詳細でのみ取得できる" do
    @membership.update!(role: :organization_admin)
    post_data = { destination: "https://generativelanguage.googleapis.com/v1beta/models/test:generateContent",
      sent_at: "2026-12-06T00:00:00Z", status: 503, gateway_request_id: "gateway-id",
      provider_request_id: "provider-id", body: { contents: [ { parts: [ { text: "監査テスト用の原文" } ] } ] } }
    event = AiAuditEvent.create!(organization: @organization, actor_user: @actor, event: "failed",
      operation: "summary", details: { provider_posts: [ post_data ] })
    foreign = Organization.create!(name: "別組織")
    AiAuditEvent.create!(organization: foreign, event: "failed", operation: "summary",
      details: { provider_posts: [ post_data ] })
    path = "/api/v1/system_admin/ai_audit_events"
    get "#{path}/#{event.id}"
    assert_response :forbidden

    @actor.update!(role: :system_admin)
    get path, params: { organization_id: @organization.id }
    assert_response :ok
    assert_equal [ event.id ], response.parsed_body.fetch("data").pluck("id")
    row = response.parsed_body.fetch("data").sole
    assert_equal 503, row.dig("provider_posts", 0, "status")
    refute_includes response.body, "監査テスト用の原文"
    assert_nil row.dig("details", "provider_posts")

    get "#{path}/#{event.id}"
    assert_response :ok
    assert_includes response.headers.fetch("Cache-Control"), "no-store"
    assert_equal post_data.deep_stringify_keys, response.parsed_body.fetch("data").sole
  end

  test "上限に達したときはクラウド解析を開始せず、上限拒否を監査に記録する" do
    configure_ai!(@organization, cloud_audio_daily_ms: 0)
    segment = create_analysis_segment!
    endpoint = "#{@path}/#{segment.ai_audio_job_id}/analyses"
    assert_no_difference "AiAudioAnalysisUsage.count" do
      post endpoint, params: { operation: "transcription", segment_id: segment.id }, as: :json
      assert_response :too_many_requests
    end
    assert_includes AiAuditEvent.where(audio_job_id: segment.ai_audio_job_id).pluck(:event), "usage_rejected"
  end

  test "金額による上限はなく、組織ごとの配分だけで受付を判断する" do
    # 廃止した月額上限の環境変数が残っていても受付に影響しない。
    key = "MITSUBACHI_AI_MONTHLY_MICRO_USD"
    previous = ENV[key]
    ENV[key] = "0"
    configure_ai!(@organization, summary_daily_requests: 0)
    segment = create_analysis_segment!
    endpoint = "#{@path}/#{segment.ai_audio_job_id}/analyses"
    segment.create_ai_audio_analysis!(source_sha256: segment.drive_item.file_hash,
      transcription: "次は新宿です。", transcription_state: "succeeded", transcription_method: "browser")

    post endpoint, params: { operation: "summary", segment_id: segment.id }, as: :json
    assert_response :too_many_requests
    post endpoint, params: { operation: "transcription", segment_id: segment.id }, as: :json
    assert_response :accepted

    rejections = AiAuditEvent.where(audio_job_id: segment.ai_audio_job_id, event: "usage_rejected")
    assert_not rejections.exists?(operation: "transcription")
    assert_equal({ "limit_scope" => "organization", "limit_period" => "daily", "limit_unit" => "request_count", "limit_maximum" => 0, "limit_used" => 0, "limit_requested" => 1 },
      rejections.find_by!(operation: "summary").details.except("reason"))

    @membership.update!(role: :organization_admin)
    @actor.update!(role: :system_admin)
    get "/api/v1/system_admin/ai_audit_events", params: { event: "usage_rejected", audio_job_id: segment.ai_audio_job_id }
    assert_response :ok
    events = response.parsed_body.fetch("data").index_by { |event| event.fetch("operation") }
    assert_equal 0, events.fetch("summary").fetch("details").fetch("limit_used")
  ensure
    ENV[key] = previous
  end

  test "名前の維持を指定した素材分割は、補正文を保存し振り分けても素材とフォルダの名前を変えない" do
    migration = ENV.fetch("MITSUBACHI_COLLECTION_SCHEMA_SQL") do
      Rails.root.join("../mitsubachi-go/internal/adapters/collectiondb/migrations/0001_collection_reviews.sql")
    end
    skip "Go の全体補正スキーマを MITSUBACHI_COLLECTION_SCHEMA_SQL で指定してください" unless File.file?(migration)

    connection = ApplicationRecord.connection
    connection.execute(File.read(migration))
    configure_ai!(@organization, { "enabled" => true, "gemini" => true, "transcription" => "browser" })
    segment = create_analysis_segment!
    job = segment.ai_audio_job
    root = @organization.drive_items.create!(name: "放送", owner_user: @actor, item_type: :directory)
    candidate = @organization.drive_items.create!(name: "到着案内", parent: root, owner_user: @actor, item_type: :directory)
    job.output_folder.update!(parent: root)
    job.update!(destination: root, processing_options: { "gemini" => true, "transcription" => "browser", "routing" => true, "keep_names" => true })
    folder_name = job.output_folder.name
    segment.create_ai_audio_analysis!(transcription_state: "succeeded", transcription_method: "browser",
      source_sha256: segment.drive_item.file_hash, transcription: "新徳到着です。",
      summary_state: "succeeded", summary: { correction_status: "applied", corrected_transcription: "新得到着です。", summary: "到着案内" })
    AiMaterials::CollectionReview.enqueue(job)
    token = "c" * 64
    connection.execute("UPDATE ai_audio_collection_reviews SET state='running', lease_token='#{token}', lease_expires_at=now()+interval '5 minutes'")
    review = AiMaterials::CollectionReview.new
    input = review.input(job.id, token)
    plan = { folder_title: "新得 駅放送", destination_id: candidate.id,
      items: [ { id: segment.id, title: "まもなく到着", text: "まもなく新得に到着します。" } ] }
    connection.execute("UPDATE ai_audio_collection_reviews SET state='applying', lease_token='#{token}', lease_expires_at=now()+interval '5 minutes', input=#{connection.quote(input.to_json)}, result=#{connection.quote(plan.to_json)}")
    review.apply(job.id, token)

    assert_equal "segment_001", segment.drive_item.reload.name
    assert_equal [ folder_name, candidate.id ], job.output_folder.reload.values_at(:name, :parent_id)
    audit = AiAuditEvent.where(audio_job_id: job.id, event: "completed", operation: "collection_review").sole
    assert_equal [ 0, false, true, true ], audit.details.values_at("renamed_count", "folder_renamed", "folder_moved", "keep_names")
  end

  test "全体補正を音声の再生成なしで反映し、失敗時は既存の名前と文章を保つ" do
    migration = ENV.fetch("MITSUBACHI_COLLECTION_SCHEMA_SQL") do
      Rails.root.join("../mitsubachi-go/internal/adapters/collectiondb/migrations/0001_collection_reviews.sql")
    end
    skip "Go の全体補正スキーマを MITSUBACHI_COLLECTION_SCHEMA_SQL で指定してください" unless File.file?(migration)

    connection = ApplicationRecord.connection
    connection.execute(File.read(migration))
    configure_ai!(@organization, { "enabled" => true, "gemini" => true, "transcription" => "browser" })
    segment = create_analysis_segment!
    job = segment.ai_audio_job
    root = @organization.drive_items.create!(name: "放送", owner_user: @actor, item_type: :directory)
    candidate = @organization.drive_items.create!(name: "到着案内", parent: root, owner_user: @actor, item_type: :directory)
    conflicting_folder = @organization.drive_items.create!(name: "新得 駅放送", parent: candidate,
      owner_user: @actor, item_type: :directory)
    job.output_folder.update!(parent: root)
    job.update!(destination: root, processing_options: { "gemini" => true, "transcription" => "browser", "routing" => true })
    original_path = job.source.absolute_storage_path
    original_name = job.source.filename
    original_folder_id = job.output_folder_id
    segment.create_ai_audio_analysis!(transcription_state: "succeeded", transcription_method: "browser",
      source_sha256: segment.drive_item.file_hash, transcription: "新徳到着です。",
      summary_state: "succeeded", summary: { correction_status: "applied", corrected_transcription: "新得到着です。", summary: "到着案内" })
    untouched = @organization.drive_items.create!(name: "002_発車案内", parent: job.output_folder,
      owner_user: @actor, item_type: :file, extension: "mp3", storage_key: "#{SecureRandom.uuid}.mp3", file_hash: "c" * 64)
    second = job.ai_audio_segments.create!(drive_item: untouched, position: 2, start_ms: 1000, end_ms: 2200)
    second.create_ai_audio_analysis!(transcription_state: "succeeded", transcription_method: "browser",
      source_sha256: untouched.file_hash, transcription: "新得から発車します。", summary_state: "succeeded",
      summary: { correction_status: "applied", corrected_transcription: "新得駅から発車します。", filename_title: "発車案内" })
    intervals = job.ai_audio_segments.order(:position).pluck(:id, :position, :start_ms, :end_ms)
    untouched_timestamp = untouched.reload.updated_at
    AiMaterials::CollectionReview.enqueue(job)
    ordinary = @organization.drive_items.create!(name: "別の音声", parent: job.output_folder,
      owner_user: @actor, item_type: :file, extension: "mp3", storage_key: "#{SecureRandom.uuid}.mp3")
    drive_path = "/api/v1/organizations/#{@organization.id}/drive_items"
    get drive_path, params: { parent_id: original_folder_id }
    assert_response :ok
    listings = response.parsed_body.index_by { |row| row.fetch("id") }
    assert_equal true, listings.fetch(segment.drive_item_id)["ai_collection_pending"]
    assert_nil listings.fetch(ordinary.id)["ai_collection_pending"]
    token = "a" * 64
    connection.execute("UPDATE ai_audio_collection_reviews SET state='running', lease_token='#{token}', lease_expires_at=now()+interval '5 minutes'")
    review = AiMaterials::CollectionReview.new
    input = review.input(job.id, token)
    assert_equal [
      { "id" => candidate.id, "path" => candidate.name },
      { "id" => conflicting_folder.id, "path" => "#{candidate.name} / #{conflicting_folder.name}" }
    ], input.fetch(:destinations)
    assert_equal [ segment.id, second.id ], input.fetch(:items).pluck(:id)
    assert_equal [ "新徳到着です。", "新得から発車します。" ], input.fetch(:items).pluck(:raw)
    assert_equal [ "新得到着です。", "新得駅から発車します。" ], input.fetch(:items).pluck(:corrected)
    assert_equal "002_発車案内.mp3", input.fetch(:items).last.fetch(:filename)
    assert_equal "発車案内", input.fetch(:items).last.fetch(:proposed_filename)
    # A plan that does not cover every material cannot be applied (the
    # worker always sends one); nothing changes.
    plan = { folder_title: "新得", items: [
      { id: segment.id, title: "まもなく到着", text: "まもなく新得に到着します。" }
    ] }
    save_plan = -> {
      connection.execute("UPDATE ai_audio_collection_reviews SET state='applying', lease_token='#{token}', lease_expires_at=now()+interval '5 minutes', input=#{connection.quote(input.to_json)}, result=#{connection.quote(plan.to_json)}")
    }
    save_plan.call
    assert_no_difference -> { AiAuditEvent.where(audio_job_id: job.id, operation: "collection_review", event: "completed").count } do
      assert_raises(AiMaterials::CollectionReview::InvalidOutput) { review.apply(job.id, token) }
    end
    assert_equal "segment_001", segment.drive_item.reload.name
    assert_nil job.source.reload.parent_id
    assert_equal "新得到着です。", segment.ai_audio_analysis.reload.result_json.fetch(:corrected_transcription)

    connection.execute("UPDATE ai_audio_collection_reviews SET state='failed', lease_token=NULL, lease_expires_at=NULL")
    post "#{@path}/#{job.id}/retry_collection_review"
    assert_response :accepted
    assert_equal "waiting", response.parsed_body.dig("data", "collection_review", "state")

    plan[:items] << { id: second.id, title: nil, text: nil }
    plan[:folder_title] = "新得 駅放送"
    plan[:destination_id] = candidate.id
    save_plan.call
    assert_no_difference "DriveItem.count" do
      review.apply(job.id, token)
      assert_raises(AiMaterials::CollectionReview::Unavailable) { review.apply(job.id, token) }
    end
    assert_equal "001-まもなく到着.mp3", segment.drive_item.reload.filename
    assert_equal "002_発車案内.mp3", untouched.reload.filename
    assert_equal untouched_timestamp, untouched.updated_at
    assert_equal intervals, job.ai_audio_segments.order(:position).pluck(:id, :position, :start_ms, :end_ms)
    audit = AiAuditEvent.where(audio_job_id: job.id, event: "completed", operation: "collection_review").sole
    assert_equal @actor.id, audit.actor_user_id
    assert_equal({ "source_id" => job.source_id, "output_folder_id" => original_folder_id, "segment_count" => 2,
      "corrected_count" => 1, "renamed_count" => 1, "folder_renamed" => true, "folder_moved" => true,
      "naming" => { "materials" => { "total" => 2, "proposed" => 1, "renamed" => 1, "same" => 0 }, "folder" => "renamed" } }, audit.details)
    assert_nil job.source.reload.parent_id
    assert_equal original_name, job.source.filename
    assert_equal "別の音声.mp3", ordinary.reload.filename
    assert_equal original_folder_id, ordinary.parent_id
    assert_equal "新得 駅放送", conflicting_folder.reload.name
    assert_equal candidate.id, conflicting_folder.parent_id
    assert_equal original_path, job.source.absolute_storage_path
    assert_equal wav, original_path.binread
    assert_equal "新得 駅放送 (1)", job.output_folder.reload.name
    assert_equal candidate.id, job.output_folder.parent_id
    assert_equal "succeeded", job.status_json.dig(:collection_review, "state")
    get drive_path, params: { parent_id: original_folder_id }
    assert_response :ok
    listings = response.parsed_body.index_by { |row| row.fetch("id") }
    assert_nil listings.fetch(segment.drive_item_id)["ai_collection_pending"]
    get "#{@path}/#{job.id}/analyses"
    assert_response :ok
    assert_equal "まもなく新得に到着します。", response.parsed_body.dig("data", 0, "analysis", "collection_transcription")
    assert_equal "新得到着です。", response.parsed_body.dig("data", 0, "analysis", "corrected_transcription")
    assert_nil response.parsed_body.dig("data", 1, "analysis", "collection_transcription")
    assert_equal "新得駅から発車します。", response.parsed_body.dig("data", 1, "analysis", "corrected_transcription")
  end

  test "二段階の素材整理は個別補正を呼ばず、文章生成と固有名詞補正が終わって確定した結果だけを反映する" do
    schema = ENV.fetch("MITSUBACHI_COLLECTION_SCHEMA_SQL") do
      Rails.root.join("../mitsubachi-go/internal/adapters/collectiondb/migrations/0001_collection_reviews.sql")
    end
    skip "Go の二段階補正スキーマが必要です" unless File.file?(schema)

    connection = ApplicationRecord.connection
    connection.execute(File.read(schema))
    configure_ai!(@organization, {
      "enabled" => true, "gemini" => true, "transcription" => "browser"
    })
    segment = create_analysis_segment!
    job = segment.ai_audio_job
    job.update!(processing_options: { "gemini" => true, "transcription" => "browser", "collection_pipeline" => "two_stage" })
    analysis = segment.create_ai_audio_analysis!(transcription_state: "succeeded",
      transcription_method: "browser", transcription: "新徳です。", source_sha256: segment.drive_item.file_hash)
    AiMaterials::SegmentAnalyses.new.enqueue(segment, "summary")
    AiMaterials::CollectionReview.enqueue(job)

    assert AiMaterials::CollectionReview.two_stage_available?
    assert_nil AiMaterials::AnalysisWorker.new.claim
    assert_equal "queued", analysis.reload.summary_state
    assert_equal false, job.status_json.fetch(:analysis_running)
    assert_equal 1, job.status_json.fetch(:transcribed_count)

    token = "a" * 64
    connection.execute("UPDATE ai_audio_collection_reviews SET state='running', lease_token='#{token}', lease_expires_at=now()+interval '5 minutes'")
    review = AiMaterials::CollectionReview.new
    snapshot = review.input(job.id, token)
    assert_equal "新徳です。", snapshot.fetch(:items).sole.fetch(:raw)
    # 文章生成が終わり、駅名の意思決定を待っている間の途中結果は、段階の状態にだけ使う。
    names = -> { [ job.output_folder.reload.name, segment.drive_item.reload.filename, analysis.reload.summary, analysis.text_model_transcription ] }
    before = names.call
    text = { folder_title: "新徳放送", items: [ { id: segment.id, text: "途中の本文です。", title: "途中" } ], complete: true }
    save = ->(progress) { connection.execute("UPDATE ai_audio_collection_reviews SET stage_progress=#{connection.quote(progress.to_json)}") }
    stages = -> { job.status_json.fetch(:collection_review).values_at("text_completed", "station_names") }
    assert_equal [ false, nil ], stages.call
    save.call({ text: text.except(:complete) })
    assert_equal [ false, nil ], stages.call
    save.call({ text: text })
    assert_equal [ true, nil ], stages.call
    get "#{@path}/#{job.id}/analyses"
    assert_response :ok
    assert_nil response.parsed_body.dig("data", 0, "analysis", "collection_transcription")
    refute_includes response.body, "途中"
    assert_raises(AiMaterials::CollectionReview::Unavailable) { review.apply(job.id, token) }
    assert_equal before, names.call
    %w[no_station_names disabled].each do |reason|
      save.call({ text: text, stations: { skipped: reason } })
      assert_equal [ true, "skipped" ], stages.call
    end
    save.call({ text: text, stations: { decisions: [], patches: [] } })
    assert_equal [ true, "completed" ], stages.call

    revised = { id: segment.id, text: "新得です。", text_model_text: "新徳でございます。" }
    plan = { folder_title: "新得放送", items: [ revised.merge(title: "到着", summary: "到着案内", formatted: "新得です。",
      model: "gemini-3.5-flash-lite") ] }
    # A plan made for materials that changed since is stale: refused with 410.
    changed = snapshot.merge("snapshot" => "changed")
    connection.execute("UPDATE ai_audio_collection_reviews SET state='applying', input=#{connection.quote(changed.to_json)}, result=#{connection.quote(plan.to_json)}")
    assert_raises(AiMaterials::CollectionReview::SourceChanged) { review.apply(job.id, token) }
    status, _, body = AiMaterials::InternalApi.new.call(Rack::MockRequest.env_for("/internal/ai/v1/collections/#{job.id}/apply",
      method: "POST", "HTTP_X_AI_LEASE" => token))
    assert_equal [ 410, "source_changed" ], [ status, JSON.parse(body.join).fetch("error") ]

    connection.execute("UPDATE ai_audio_collection_reviews SET state='applying', input=#{connection.quote(snapshot.to_json)}, result=#{connection.quote(plan.to_json)}")
    review.apply(job.id, token)
    # The model that answered is recorded, on the analysis, the reservation and the audit.
    assert_equal "gemini-3.5-flash-lite", analysis.reload.summary_model
    assert_equal "gemini-3.5-flash-lite", analysis.ai_audio_analysis_usages.sole.model
    assert_equal "gemini-3.5-flash-lite", AiAuditEvent.where(analysis_id: analysis.id, event: "completed", operation: "summary").last.details["model"]

    assert_equal "新得放送", job.output_folder.reload.name
    assert_equal "001-到着.mp3", segment.drive_item.reload.filename
    assert_equal "新徳です。", analysis.reload.transcription
    assert_equal "新得です。", analysis.summary.fetch("corrected_transcription")
    assert_equal "新徳でございます。", analysis.text_model_transcription
    assert_equal "新得です。", analysis.summary.fetch("formatted_transcription")
    assert_equal "到着案内", analysis.summary.fetch("summary")
    assert_equal "consumed", analysis.ai_audio_analysis_usages.sole.state
    assert_equal "succeeded", job.status_json.dig(:collection_review, "state")
  end

  test "全体補正の応答に含まれなかった素材は原文のまま残し、答えを得た素材の利用量だけを確定する" do
    job, analyses, token = create_applying_review!
    AiMaterials::CollectionReview.new.apply(job.id, token)
    assert_equal %w[succeeded succeeded], analyses.map { |analysis| analysis.reload.summary_state }
    assert_equal %w[consumed unknown], analyses.map { |analysis| analysis.ai_audio_analysis_usages.sole.state }
    assert_equal 1, AiAudioAnalysisUsage.period_totals(@organization.id, "summary", :request_count, { daily: 1.day.ago }).fetch(:daily)
  end

  test "文字起こしの欠けた素材だけに印を付けて全体補正へ渡し、ほかの素材の入力は変えない" do
    job, _analyses, token = create_applying_review!
    ApplicationRecord.connection.execute("UPDATE ai_audio_collection_reviews SET state = 'running'")
    review = AiMaterials::CollectionReview.new
    before = review.input(job.id, token).fetch(:items)
    assert(before.none? { |item| item.key?(:transcript_missing) })

    first, second = job.ai_audio_segments.order(:position).to_a
    job.ai_audio_transcription_batches.create!(position: 1, state: "completed", duration_ms: 1000, available_at: Time.current, segment_ids: [ second.id ],
      parts: [ { "start_ms" => 0, "end_ms" => 1000, "source_start_ms" => second.start_ms, "source_end_ms" => second.end_ms } ],
      results: { recovery: { status: "partial", reasons: [ "repetition" ], missing: [ [ second.start_ms, second.end_ms ] ], gaps: [] } })
    after = review.input(job.id, token).fetch(:items)
    assert_equal [ first.id, second.id ], after.pluck(:id)
    assert_equal [ before.first, before.last.merge(transcript_missing: true) ], after
  end

  test "全体補正の反映前に利用者が削除した素材だけは、失敗しても利用枠を返さない" do
    job, analyses, token = create_applying_review!
    analyses.first.ai_audio_segment.drive_item.update!(deleted_at: Time.current)
    assert_raises(AiMaterials::CollectionReview::Unavailable) { AiMaterials::CollectionReview.new.apply(job.id, token) }
    usages = analyses.map { |analysis| analysis.ai_audio_analysis_usages.sole }
    assert_equal [ [ "reserved", false ], [ "reserved", true ] ], usages.map { |usage| [ usage.state, usage.refund_on_failure ] }
    # この後で Go が、理由を区別せずに失敗を確定する。
    AiAudioAnalysisUsage.where(id: usages.map(&:id)).update_all(state: "unknown")
    assert_equal [ usages.first.id ], AiAudioAnalysisUsage.counted.where(id: usages.map(&:id)).ids
  end

  test "Whisperの処理が期限切れになったら返し、送った後に素材が削除されていたら返さない" do
    kept, deleted = Array.new(2) { reserved_transcription! }
    deleted.ai_audio_segment.drive_item.update!(deleted_at: Time.current)
    [ kept, deleted ].each { |analysis| analysis.update!(transcription_state: "running", lease_token: SecureRandom.uuid, lease_expires_at: 1.second.ago) }
    AiMaterials::AnalysisWorker.new.claim
    assert_equal %w[analysis_timeout analysis_timeout], [ kept, deleted ].map { |analysis| analysis.reload.error_code }
    usages = [ kept, deleted ].map { |analysis| analysis.ai_audio_analysis_usages.sole }
    assert_equal %w[unknown unknown], usages.map(&:state)
    assert_equal [ usages.last.id ], AiAudioAnalysisUsage.counted.where(id: usages.map(&:id)).ids
  end

  # 2つの素材のうち1つだけに答えがある案を、反映する直前の全体補正。表は Go のものから使う列だけを作る。
  def create_applying_review!
    connection = ApplicationRecord.connection
    connection.execute(<<~SQL)
      CREATE TABLE ai_audio_collection_reviews (audio_job_id bigint PRIMARY KEY, state text, error_code text, input jsonb, result jsonb,
        stage_progress jsonb, lease_token text, lease_expires_at timestamptz);
      CREATE FUNCTION public.finish_ai_audio_collection_apply(job_id bigint, token text) RETURNS boolean LANGUAGE sql AS $$
        WITH changed AS (UPDATE ai_audio_collection_reviews SET state='succeeded'
          WHERE audio_job_id=job_id AND state='applying' AND lease_token=token RETURNING 1)
        SELECT EXISTS (SELECT 1 FROM changed)
      $$;
    SQL
    configure_ai!(@organization, { "enabled" => true, "gemini" => true, "transcription" => "browser" })
    first = create_analysis_segment!
    job = first.ai_audio_job
    job.update!(processing_options: { "gemini" => true, "transcription" => "browser", "collection_pipeline" => "two_stage" })
    item = @organization.drive_items.create!(name: "segment_002", owner_user: @actor, item_type: :file, parent: job.output_folder,
      extension: "mp3", storage_key: "#{SecureRandom.uuid}.mp3", content_type: "audio/mpeg", file_hash: "c" * 64)
    segments = [ first, job.ai_audio_segments.create!(drive_item: item, position: 2, start_ms: 1000, end_ms: 2000) ]
    analyses = segments.map do |segment|
      analysis = segment.create_ai_audio_analysis!(transcription_state: "succeeded", transcription_method: "browser",
        transcription: "次は東京です。", source_sha256: segment.drive_item.file_hash)
      AiMaterials::SegmentAnalyses.new.enqueue(segment, "summary")
      analysis
    end
    token = "c" * 64
    connection.execute("INSERT INTO ai_audio_collection_reviews (audio_job_id, state, lease_token, lease_expires_at) " \
      "VALUES (#{job.id}, 'running', '#{token}', now() + interval '5 minutes')")
    input = AiMaterials::CollectionReview.new.input(job.id, token)
    plan = { folder_title: nil, items: [ { id: segments.first.id, text: "次は東京です。", title: "到着", model: "gemini-3.5-flash-lite" },
      { id: segments.last.id, text: "次は東京です。", title: nil } ] }
    connection.execute("UPDATE ai_audio_collection_reviews SET state='applying', input=#{connection.quote(input.to_json)}, result=#{connection.quote(plan.to_json)}")
    [ job, analyses, token ]
  end

  def reserved_transcription!
    segment = create_analysis_segment!
    AiMaterials::SegmentAnalyses.new.enqueue(segment, "transcription")
    segment.reload.ai_audio_analysis
  end

  test "全体補正の再試行は予約上限を確認し失敗時に全体の状態も戻す" do
    connection = ApplicationRecord.connection
    connection.execute(<<~SQL)
      CREATE TABLE ai_audio_collection_reviews (audio_job_id bigint PRIMARY KEY, state text, error_code text);
      CREATE FUNCTION public.retry_ai_audio_collection_review(job_id bigint) RETURNS boolean LANGUAGE sql AS $$
        WITH changed AS (UPDATE ai_audio_collection_reviews SET state='waiting'
          WHERE audio_job_id=job_id AND state='failed' RETURNING 1)
        SELECT EXISTS (SELECT 1 FROM changed)
      $$;
    SQL
    configure_ai!(@organization, { "enabled" => true, "gemini" => true, "transcription" => "browser" },
      summary_daily_requests: 1)
    segment = create_analysis_segment!
    job = segment.ai_audio_job
    job.update!(processing_options: { "gemini" => true, "transcription" => "browser", "collection_pipeline" => "two_stage" })
    analysis = segment.create_ai_audio_analysis!(transcription_state: "succeeded", transcription_method: "browser",
      source_sha256: segment.drive_item.file_hash, transcription: "テスト原文",
      summary_state: "failed", error_code: "collection_review_failed")
    analysis.with_lock { AiMaterials::UsageBudget.new.reserve!(analysis, "summary").update!(state: "unknown", refund_on_failure: false) }
    connection.execute("INSERT INTO ai_audio_collection_reviews (audio_job_id, state) VALUES (#{job.id}, 'failed')")

    # An allocation switched off refuses, and the review stays failed.
    configure_ai!(@organization, summary_daily_requests: 0)
    post "#{@path}/#{job.id}/retry_collection_review"
    assert_response :too_many_requests
    assert_equal "failed", connection.select_value("SELECT state FROM ai_audio_collection_reviews")
    assert_equal "failed", analysis.reload.summary_state
    assert_equal [ "unknown" ], analysis.ai_audio_analysis_usages.pluck(:state)

    # An allocation used up for today accepts the retry; the summary waits
    # for the next UTC day without a reservation, and the review reserves it.
    configure_ai!(@organization, summary_daily_requests: 1)
    post "#{@path}/#{job.id}/retry_collection_review"
    assert_response :accepted
    assert_equal "waiting", connection.select_value("SELECT state FROM ai_audio_collection_reviews")
    assert_equal [ "queued", "quota_waiting", Time.current.utc.beginning_of_day + 1.day ],
      analysis.reload.slice(:summary_state, :error_code, :available_at).values
    assert_equal [ "unknown" ], analysis.ai_audio_analysis_usages.pluck(:state)

    connection.execute("UPDATE ai_audio_collection_reviews SET state = 'failed'")
    analysis.update_columns(summary_state: "failed", error_code: "collection_review_failed", available_at: nil)
    configure_ai!(@organization, summary_daily_requests: 2)
    before = analysis.updated_at
    post "#{@path}/#{job.id}/retry_collection_review"
    assert_response :accepted
    assert_equal "waiting", connection.select_value("SELECT state FROM ai_audio_collection_reviews")
    assert_equal "queued", analysis.reload.summary_state
    assert_equal before, analysis.updated_at
    assert_equal %w[reserved unknown], analysis.ai_audio_analysis_usages.order(:state).pluck(:state)
  end

  test "個別補正を適用できなかった場合も保存した原文で全体補正へ進める" do
    migration = ENV.fetch("MITSUBACHI_COLLECTION_SCHEMA_SQL") do
      Rails.root.join("../mitsubachi-go/internal/adapters/collectiondb/migrations/0001_collection_reviews.sql")
    end
    skip "Go の全体補正スキーマが必要です" unless File.file?(migration)

    connection = ApplicationRecord.connection
    connection.execute(File.read(migration))
    configure_ai!(@organization, { "enabled" => true, "gemini" => true, "transcription" => "browser" })
    segment = create_analysis_segment!
    job = segment.ai_audio_job
    job.update!(processing_options: { "gemini" => true, "transcription" => "browser" })
    analysis = segment.create_ai_audio_analysis!(transcription_state: "succeeded", transcription_method: "browser",
      source_sha256: segment.drive_item.file_hash, transcription: "案内の原文。",
      summary_state: "succeeded", summary: { correction_status: "not_applied", summary: "案内" })
    AiMaterials::CollectionReview.enqueue(job)
    token = "b" * 64
    connection.execute("UPDATE ai_audio_collection_reviews SET state='running', lease_token='#{token}', lease_expires_at=now()+interval '5 minutes'")

    get "#{@path}/#{job.id}"
    assert_response :ok
    assert_equal 0, response.parsed_body.dig("data", "failed_count")
    input = AiMaterials::CollectionReview.new.input(job.id, token).fetch(:items).sole
    assert_equal "案内の原文。", input.fetch(:raw)
    assert_nil input.fetch(:corrected)

    analysis.update!(summary_state: "failed")
    assert_equal 1, job.reload.status_json.fetch(:failed_count)
    assert_raises(AiMaterials::CollectionReview::Unavailable) { AiMaterials::CollectionReview.new.input(job.id, token) }
  end

  test "指定フォルダと処理範囲を記録し、ブラウザ処理を明示的に再開する" do
    schema = ENV.fetch("MITSUBACHI_COLLECTION_SCHEMA_SQL", Rails.root.join("../mitsubachi-go/internal/adapters/collectiondb/migrations/0001_collection_reviews.sql"))
    migration = Pathname.new(schema).dirname.join("0002_browser_audio_runs.sql")
    skip "Go のブラウザ処理スキーマが必要です" unless File.file?(migration)

    connection = ApplicationRecord.connection
    connection.execute(File.read(migration))
    configure_ai!(@organization, { "enabled" => true, "detection" => "browser_vad", "transcription" => "browser", "gemini" => true })
    audio = create_audio!(organization: @organization)
    audio.update!(file_hash: Digest::SHA256.hexdigest(wav))
    root = @organization.drive_items.create!(name: "保存先", owner_user: @actor, item_type: :directory)
    token = SecureRandom.uuid
    body = { source_ids: [ audio.id ], submission_id: SecureRandom.uuid, organize: true,
      destination_id: root.id, browser_lease: token, settings: { scope: "transcription", mode: "fast", model: "large" } }
    post @path, params: body.deep_merge(settings: { mode: "server", model: "auto" }), as: :json
    assert_response :unprocessable_content
    post @path, params: body, as: :json
    assert_response :accepted
    data = response.parsed_body.fetch("data").sole
    job = AiAudioJob.find(data.fetch("id"))
    folder_id = job.output_folder_id
    assert_equal root.id, job.output_folder.parent_id
    assert_equal folder_id, audio.reload.parent_id
    assert_equal false, job.processing_options["gemini"]
    assert_equal "active", data["browser_run_state"]
    assert data.fetch("browser_vad_pending")
    assert_nil AiMaterials::WorkerJobs.new.claim

    run_path = "#{@path}/#{job.id}/browser_run"
    audit = AiAuditEvent.where(audio_job_id: job.id)
    failure = { stage: "model", code: "no_progress", attempt: "webgpu-turbo", text: "保存しない情報" }
    assert_no_difference -> { audit.where(event: "failed").count } do
      post run_path, params: { transition: "pause", browser_lease: SecureRandom.uuid, failure: failure }, as: :json
      assert_response :conflict
    end
    assert_difference -> { audit.where(event: "failed").count } do
      post run_path, params: { transition: "pause", browser_lease: token, failure: failure }, as: :json
      assert_response :ok
    end
    assert_equal "interrupted", response.parsed_body.dig("data", "browser_run_state")
    assert_equal({ "source_id" => audio.id, "stage" => "model", "reason" => "no_progress",
      "execution_mode" => "fast", "configured_mode" => "fast", "attempt" => "webgpu-turbo",
      "model" => "onnx-community/whisper-large-v3-turbo" }, audit.where(event: "failed").sole.details)
    assert_nil AiMaterials::WorkerJobs.new.claim
    configure_ai!(@organization, { "enabled" => true, "detection" => "browser_vad", "transcription" => "cloud" })
    new_token = SecureRandom.uuid
    post run_path, params: { transition: "resume", browser_lease: new_token, mode: "standard", model: "auto" }, as: :json
    assert_response :conflict
    configure_ai!(@organization, { "enabled" => true, "detection" => "browser_vad", "transcription" => "browser" })
    assert_no_difference "DriveItem.count" do
      post run_path, params: { transition: "resume", browser_lease: new_token, mode: "standard", model: "auto" }, as: :json
      assert_response :ok
    end
    assert_equal "standard", job.reload.processing_options["mode"]
    assert_equal folder_id, job.output_folder_id
    post run_path, params: { transition: "heartbeat", browser_lease: token }, as: :json
    assert_response :conflict
    vad = { schema_version: 1, method: "browser", model: "silero-vad-legacy",
      duration_ms: 10, speech_ms: 0, segment_count: 0, segments: [], source_sha256: audio.file_hash }
    vad_path = "#{@path}/#{job.id}/complete_browser_vad"
    post vad_path, params: { browser_vad: vad, browser_lease: token }, as: :json
    assert_response :conflict
    post vad_path, params: { browser_vad: vad, browser_lease: new_token }, as: :json
    assert_response :accepted
    refute response.parsed_body.dig("data", "browser_vad_pending")
    assert AiAudioJob.ready_to_split.exists?(job.id)
    legacy = AiAudioJob.create!(organization: @organization, organization_membership: @membership,
      source: audio, submission_id: SecureRandom.uuid, state: "queued", processing_options: job.processing_options)
    newer = 20.times.map do
      AiAudioJob.create!(organization: @organization, organization_membership: @membership,
        source: audio, submission_id: SecureRandom.uuid, state: "completed")
    end
    get @path
    data = response.parsed_body.fetch("data")
    assert_equal "active", data.find { |entry| entry["id"] == job.id }["browser_run_state"]
    assert_equal "interrupted", data.find { |entry| entry["id"] == legacy.id }["browser_run_state"]
    assert_equal newer.size + 2, data.size

    connection.execute("UPDATE ai_browser_audio_runs SET expires_at=now()-interval '1 second' WHERE audio_job_id=#{job.id}")
    job.update!(state: "failed", error_code: "split_failed")
    assert_difference -> { audit.where(event: "interrupted").count } do
      assert_nil AiMaterials::WorkerJobs.new.claim
      assert_nil AiMaterials::WorkerJobs.new.claim
    end
    interruption = audit.where(event: "interrupted").sole
    assert_equal "browser_lease_expired", interruption.details.fetch("reason")
    assert_equal "split", interruption.details.fetch("stage")
    assert_nil AiMaterials::BrowserRun.lease(job)["lease_token"]
    get @path
    assert_equal "interrupted", response.parsed_body.fetch("data").find { |entry| entry["id"] == job.id }["browser_run_state"]
    assert_equal "failed", job.reload.state
    resumed_token = SecureRandom.uuid
    post run_path, params: { transition: "resume", browser_lease: resumed_token }, as: :json
    assert_response :ok
    assert_equal "queued", job.reload.state
    assert_nil job.error_code
    assert_equal vad.stringify_keys, job.browser_vad
    assert AiAudioJob.ready_to_split.exists?(job.id)

    post run_path, params: { transition: "pause", browser_lease: resumed_token }, as: :json
    assert_response :ok
    post run_path, params: { transition: "end", browser_lease: resumed_token }, as: :json
    assert_response :ok
    assert_equal "ended", response.parsed_body.dig("data", "browser_run_state")
    assert_nil AiMaterials::WorkerJobs.new.claim
    assert_equal folder_id, audio.reload.parent_id
  end

  test "元音声の最大サイズはシステム共通設定で判定し、区間ファイルの上限とは分ける" do
    AiSystemSetting.create!(max_source_bytes: 1.megabyte)
    large = create_audio!(organization: @organization, content: wav(1.megabyte))
    post @path, params: { source_ids: [ large.id ], submission_id: SecureRandom.uuid }, as: :json
    assert_response :content_too_large
    # 区間ファイルは内部の上限で判定し、元音声の設定に左右されない。
    assert_equal large.absolute_storage_path.to_s, AiMaterials::AudioSource.segment_path!(large)

    AiSystemSetting.current.update!(max_source_bytes: 2.megabytes)
    post @path, params: { source_ids: [ large.id ], submission_id: SecureRandom.uuid }, as: :json
    assert_response :accepted
    AiSystemSetting.current.update!(max_source_bytes: 1.megabyte)
    assert_nil AiMaterials::WorkerJobs.new.claim
    assert_equal "source_unavailable", AiAudioJob.find(response.parsed_body.dig("data", 0, "id")).error_code
  end

  test "claim は音声処理の値と長さ・区間数の上限を Go に渡す" do
    audio = create_audio!(organization: @organization)
    post @path, params: { source_ids: [ audio.id ], submission_id: SecureRandom.uuid }, as: :json
    assert_response :accepted
    options = AiMaterials::WorkerJobs.new.claim.fetch(:split_options)
    assert_equal({ "bitrate_kbps" => 96, "minimum_silence_ms" => 500, "noise_db" => -35, "padding_ms" => 150,
      "browser_transcription" => false, "maximum_duration_ms" => AiMaterials::Limits::DEFAULT_MAX_SOURCE_DURATION_MS,
      "maximum_segments" => AiMaterials::Limits::DEFAULT_MAX_SEGMENTS, "compression_enabled" => true, "compression_threshold_db" => 18 }, options)

    configure_ai!(@organization, { "enabled" => true, "transcription" => "browser", "noise_db" => -40 })
    second = create_audio!(organization: @organization)
    post @path, params: { source_ids: [ second.id ], submission_id: SecureRandom.uuid }, as: :json
    assert_response :accepted
    options = AiMaterials::WorkerJobs.new.claim.fetch(:split_options)
    assert_equal [ -40, true, AiMaterials::Limits::BROWSER_SEGMENT_MS ], options.values_at("noise_db", "browser_transcription", "maximum_segment_ms")
  end

  test "選択件数と分割上限は共通設定に従い、開始済みジョブには保存した値を使う" do
    setting = AiSystemSetting.create!(max_sources: 1, max_source_duration_ms: 8.hours.in_milliseconds.to_i, max_segments: 12, compression_enabled: false, compression_threshold_db: 25, audio_speed: 1.25, maximum_pause_ms: 600)
    first = create_audio!(organization: @organization)
    second = create_audio!(organization: @organization)
    post @path, params: { source_ids: [ first.id, second.id ], submission_id: SecureRandom.uuid }, as: :json
    assert_response :bad_request
    post @path, params: { source_ids: [ first.id ], submission_id: SecureRandom.uuid }, as: :json
    assert_response :accepted
    job = AiAudioJob.find(response.parsed_body.dig("data", 0, "id"))
    assert_equal({ "max_source_duration_ms" => 8.hours.in_milliseconds.to_i, "max_segments" => 12, "compression_enabled" => false, "compression_threshold_db" => 25, "audio_speed" => 1.25, "maximum_pause_ms" => 600 }, job.split_limits)
    setting.update!(max_sources: 2, max_source_duration_ms: 4.hours.in_milliseconds.to_i, max_segments: 5, compression_enabled: true, compression_threshold_db: 15)
    lease = AiMaterials::WorkerJobs.new.claim
    assert_equal [ 8.hours.in_milliseconds.to_i, 12, false, 25 ], lease.fetch(:split_options).values_at("maximum_duration_ms", "maximum_segments", "compression_enabled", "compression_threshold_db")
    post @path, params: { source_ids: [ second.id ], submission_id: SecureRandom.uuid }, as: :json
    assert_response :accepted
    lease = AiMaterials::WorkerJobs.new.claim
    assert_equal [ 4.hours.in_milliseconds.to_i, 5, true, 15 ], lease.fetch(:split_options).values_at("maximum_duration_ms", "maximum_segments", "compression_enabled", "compression_threshold_db")
  end

  test "無音の上限は開始時の共通設定を使い、Go への計画と送信の依頼に付ける" do
    configure_ai!(@organization, { "enabled" => true, "transcription" => "cloud" }, provider: "gemini_transcribe")
    setting = AiSystemSetting.create!(maximum_pause_ms: 600)
    post @path, params: { source_ids: [ create_audio!(organization: @organization).id ], submission_id: SecureRandom.uuid, organize: true }, as: :json
    assert_response :accepted
    setting.update!(maximum_pause_ms: 1_000)
    lease = AiMaterials::WorkerJobs.new.claim
    assert_equal [ true, 600 ], lease.fetch(:split_options).values_at("plan_transcription", "maximum_pause_ms")
    plan = ->(pause) {
      [ { "duration_ms" => 800 + pause, "parts" => [ { "start_ms" => 0, "end_ms" => 400, "source_start_ms" => 0, "source_end_ms" => 400 },
        { "start_ms" => 400 + pause, "end_ms" => 800 + pause, "source_start_ms" => 3_600, "source_end_ms" => 4_000 } ] } ]
    }
    recognition = [ [ [ 0, 400 ], [ 3_600, 4_000 ] ] ]
    assert_equal 422, post_part(lease, "complete", [ [ 0, 4_000 ] ], recognition: recognition, transcription_batches: plan.call(1_000)).status
    response = post_part(lease, "complete", [ [ 0, 4_000 ] ], recognition: recognition, transcription_batches: plan.call(600))
    assert_equal 200, response.status, response.body
    assert_equal [ 600, 1_400 ], AiMaterials::BatchTranscription.new.claim.values_at(:maximum_pause_ms, :duration_ms)
  end

  test "無音の上限の設定より前に始めたジョブは、一律250msのままにする" do
    job = AiAudioJob.new(split_limits: AiMaterials::Limits.current_split_limits.except("maximum_pause_ms"))
    assert_equal 250, job.maximum_pause_ms
    assert_equal 1_000, AiAudioJob.new.maximum_pause_ms, "まだ写していないジョブは、いまの共通設定を使う"
  end

  test "利用者の設定 API は入力の確認に使う上限を返す" do
    AiSystemSetting.create!(max_source_bytes: 200.megabytes)
    get "/api/v1/organizations/#{@organization.id}/audio_preferences"
    assert_response :ok
    limits = response.parsed_body.dig("data", "limits")
    assert_equal 200.megabytes, limits.fetch("max_source_bytes")
    assert_equal AiMaterials::Limits::DEFAULT_MAX_SOURCES, limits.fetch("max_sources")
    assert_equal AiMaterials::Limits::DEFAULT_MAX_SEGMENTS, limits.fetch("max_segments")
  end

  test "長い音声の区間を分けて受け取り、失敗した分割は公開済みの区間の続きから再開する" do
    configure_ai!(@organization, { "enabled" => true, "transcription" => "cloud" })
    audio = create_audio!(organization: @organization)
    post @path, params: { source_ids: [ audio.id ], submission_id: SecureRandom.uuid }, as: :json
    assert_response :accepted
    worker = AiMaterials::WorkerJobs.new
    lease = worker.claim
    assert_equal [ 0, 0 ], lease.values_at(:published_segments, :published_until_ms)
    job = AiAudioJob.find(lease[:id])
    expires = job.lease_expires_at

    travel 1.minute do
      assert_equal 200, post_part(lease, "segments", [ [ 0, 1000 ], [ 2000, 3000 ] ], offset: 0).status
    end
    job.reload
    assert_equal "running", job.state
    assert_operator job.lease_expires_at, :>, expires
    assert_equal [ 1, 2 ], job.ai_audio_segments.order(:position).pluck(:position)
    assert_equal 0, AiAudioAnalysis.where(ai_audio_segment: job.ai_audio_segments).count, "解析は分割の完了後に予約する"
    # 公開済みの数と合わない offset、前の区間と重なる区間、offset の無い従来の完了は受け付けない。
    assert_equal 422, post_part(lease, "segments", [ [ 4000, 5000 ] ], offset: 1).status
    assert_equal 422, post_part(lease, "segments", [ [ 2500, 5000 ] ], offset: 2).status
    assert_equal 422, post_part(lease, "complete", [ [ 4000, 5000 ] ]).status

    worker.fail(job_id: job.id, token: lease[:lease_token])
    assert_equal 2, job.ai_audio_segments.count, "公開済みの区間は残す"
    job.update!(state: "queued", error_code: nil)
    lease = worker.claim
    assert_equal [ 2, 3000 ], lease.values_at(:published_segments, :published_until_ms)
    assert_equal 200, post_part(lease, "complete", [ [ 4000, 5000 ] ], offset: 2).status
    job.reload
    assert_equal "completed", job.state
    assert_equal [ [ 1, 0 ], [ 2, 2000 ], [ 3, 4000 ] ], job.ai_audio_segments.order(:position).pluck(:position, :start_ms)
    assert_equal %w[queued queued queued], job.ai_audio_segments.map { |segment| segment.ai_audio_analysis.transcription_state }
    assert_equal 3, AiAuditEvent.where(audio_job_id: job.id, event: "completed", operation: "split").sole.details.fetch("segment_count")
  end

  test "AI認識用の範囲だけを文字起こしに送り、結果は素材の区間に戻す" do
    source = create_audio!(organization: @organization)
    configure_ai!(@organization, AiMaterials::ProcessingOptions::DEFAULTS.merge("enabled" => true, "transcription" => "cloud"),
      provider: "gemini_transcribe")
    post @path, params: { source_ids: [ source.id ], submission_id: SecureRandom.uuid, organize: true }, as: :json
    assert_response :accepted

    lease = AiMaterials::WorkerJobs.new.claim
    assert_equal [ 150, 250 ], lease.dig(:split_options).values_at("recognition_before_ms", "recognition_after_ms")
    assert lease.dig(:split_options, "plan_transcription")
    # 素材1は発話の間（1000〜2500ms）を除いた2つの範囲。Go はそれを録音の上で1つの要求に計画する。
    response = post_part(lease, "complete", [ [ 0, 4000 ], [ 5000, 6000 ] ], recognition: [ [ [ 200, 1000 ], [ 2500, 3500 ] ], [ [ 0, 1000 ] ] ],
      transcription_batches: [ { "duration_ms" => 2800, "parts" => [
        { "start_ms" => 0, "end_ms" => 800, "source_start_ms" => 200, "source_end_ms" => 1000 },
        { "start_ms" => 800, "end_ms" => 1800, "source_start_ms" => 2500, "source_end_ms" => 3500 },
        { "start_ms" => 1800, "end_ms" => 2800, "source_start_ms" => 5000, "source_end_ms" => 6000 } ] } ])
    assert_equal 200, response.status, response.body
    first, second = AiAudioJob.find(lease[:id]).ai_audio_segments.order(:position).to_a
    assert_equal [ [ 200, 1000 ], [ 2500, 3500 ] ], first.recognition_ranges
    assert_equal 1800, AiMaterials::RecognitionRanges.duration_ms(first)

    scheduler = AiMaterials::BatchTranscription.new
    batch = scheduler.claim
    assert_equal [ [ 0, 800, 200, 1000 ], [ 800, 1800, 2500, 3500 ], [ 1800, 2800, 5000, 6000 ] ],
      batch.fetch(:parts).map { |part| part.values_at("start_ms", "end_ms", "source_start_ms", "source_end_ms") }
    assert_equal 2800, batch.fetch(:duration_ms)
    assert_equal [ first.id, second.id ], AiAudioTranscriptionBatch.find(batch.fetch(:id)).segment_ids
    scheduler.permit(batch.fetch(:id), batch.fetch(:lease_token))
    assert_equal 1800, first.ai_audio_analysis.ai_audio_analysis_usages.sole.audio_ms
    result = go_result(batch, texts: [ "次は", "品川です", nil ])
    scheduler.complete(batch.fetch(:id), batch.fetch(:lease_token), result.merge("request_count" => 1))

    analysis = first.ai_audio_analysis.reload
    assert_equal "次は品川です", analysis.transcription
    assert_nil analysis.transcription_segments
    words = job_words(lease[:id])
    assert_equal [ [ 300, 700, first.id, "time" ], [ 2600, 3000, first.id, "time" ] ],
      words.map { |word| [ word.start_ms, word.end_ms, word.ai_audio_segment_id, word.attribution ] }
    assert_equal [ 100, 900 ], words.map(&:provider_start_ms)
    assert_equal [ "succeeded", "" ], [ second.ai_audio_analysis.reload.transcription_state, second.ai_audio_analysis.transcription ]
  end

  test "音声長と削減率・処理時間を、ファイル・送信バッチ・ジョブの単位で監査ログに残す" do
    source = create_audio!(organization: @organization)
    configure_ai!(@organization, AiMaterials::ProcessingOptions::DEFAULTS.merge("enabled" => true, "transcription" => "cloud"),
      provider: "gemini_transcribe")
    post @path, params: { source_ids: [ source.id ], submission_id: SecureRandom.uuid, organize: true }, as: :json
    lease = AiMaterials::WorkerJobs.new.claim
    response = post_part(lease, "complete", [ [ 0, 4000 ], [ 5000, 6000 ] ], recognition: [ [ [ 200, 1000 ], [ 2500, 3500 ] ], [ [ 0, 1000 ] ] ],
      transcription_batches: [ { "duration_ms" => 2800, "parts" => [
        { "start_ms" => 0, "end_ms" => 800, "source_start_ms" => 200, "source_end_ms" => 1000 },
        { "start_ms" => 800, "end_ms" => 1800, "source_start_ms" => 2500, "source_end_ms" => 3500 },
        { "start_ms" => 1800, "end_ms" => 2800, "source_start_ms" => 5000, "source_end_ms" => 6000 } ] } ],
      metrics: { source_duration_ms: 10_000, detection: "silence", detect_ms: 40, encode_ms: 60,
        compression: { stages: %w[pauses stationary], input_ms: 4000, pauses_removed_ms: 800, stationary_removed_ms: 400, analysis_ms: 25 } })
    assert_equal 200, response.status, response.body

    # ファイル単位：元 10 秒 → 素材 5 秒（2 区間）→ AI認識用 2.8 秒（3 範囲）。
    # AI認識用は、発話検出で 4 秒 → 間の圧縮で 3.2 秒 → 定常区間の圧縮で 2.8 秒。
    split = AiAuditEvent.find_by!(audio_job_id: lease[:id], operation: "split", event: "completed").details
    assert_equal({ "material_kind" => "files", "source_duration_ms" => 10_000, "material_count" => 2, "material_ms" => 5000,
      "recognition_count" => 3, "recognition_ms" => 2800, "source_to_material_reduction_percent" => 50.0,
      "material_to_recognition_reduction_percent" => 44.0, "total_reduction_percent" => 72.0, "detection" => "silence",
      "detect_ms" => 40, "encode_ms" => 60, "preprocessing_ms" => 125,
      "compression_stages" => %w[pauses stationary], "vad_recognition_ms" => 4000, "vad_removed_ms" => 1000,
      "vad_reduction_percent" => 20.0, "pauses_removed_ms" => 800, "pauses_reduction_percent" => 20.0,
      "stationary_removed_ms" => 400, "stationary_reduction_percent" => 12.5, "analysis_ms" => 25 }, split.except("segment_count"))

    # 送信バッチ：1 回目は提供元の障害で再試行、2 回目で完了。複数バッチを結合した要求（全体 3.3 秒）。
    # 同じ録音の範囲は詰めて並べるので、バッチの中に空白は無い。
    scheduler = AiMaterials::BatchTranscription.new
    batch = scheduler.claim
    scheduler.permit(batch.fetch(:id), batch.fetch(:lease_token))
    scheduler.fail(batch.fetch(:id), batch.fetch(:lease_token), { "reason" => "provider_unavailable", "retryable" => true,
      "retry_at" => 1.second.from_now.iso8601, "sent_audio_ms" => 3050, "request_audio_ms" => 3300, "render_ms" => 5,
      "transcribe_ms" => 900, "dispatch_id" => SecureRandom.uuid })
    AiAudioTranscriptionBatch.find(batch.fetch(:id)).update!(available_at: 1.second.ago)
    batch = scheduler.claim
    scheduler.permit(batch.fetch(:id), batch.fetch(:lease_token))
    scheduler.complete(batch.fetch(:id), batch.fetch(:lease_token), go_result(batch, texts: %w[次は 次は 次は]).merge("request_count" => 1,
      "sent_audio_ms" => 3050, "request_audio_ms" => 3050, "render_ms" => 7, "transcribe_ms" => 800))

    retried, completed = AiAuditEvent.where(audio_job_id: lease[:id], operation: "transcription", event: %w[retry_scheduled completed])
      .order(:id).map(&:details)
    assert_equal [ 2800, 3, 5000, 2800, 0, 3050, 3300 ],
      retried.values_at("audio_ms", "part_count", "material_ms", "recognition_ms", "gap_ms", "sent_audio_ms", "request_audio_ms")
    assert_equal [ 3050, 3050, 800 ], completed.values_at("sent_audio_ms", "request_audio_ms", "transcribe_ms")

    # ジョブ単位：処理対象は 2.8 秒、実際に送ったのは再試行を含めて 6.1 秒。
    summary = AiAuditEvent.find_by!(audio_job_id: lease[:id], event: "audio_metrics").details
    assert_equal [ "gemini_transcribe", "files", 10_000, 5000, 2800, 0, 6100, 2, 217.9, 12, 1700, 72.0, 2 ],
      summary.values_at("transcription_method", "material_kind", "source_duration_ms", "material_ms", "logical_input_ms", "gap_ms",
        "sent_audio_ms", "send_attempts", "sent_to_logical_ratio_percent", "transcription_prepare_ms", "transcribe_ms",
        "total_reduction_percent", "succeeded_count")
    assert_equal [ %w[pauses stationary], 800, 400, 125 ],
      summary.values_at("compression_stages", "pauses_removed_ms", "stationary_removed_ms", "preprocessing_ms")
  end

  test "AI認識用の範囲が区間と合わなければ区間を公開しない" do
    create_audio!(organization: @organization)
    configure_ai!(@organization, AiMaterials::ProcessingOptions::DEFAULTS.merge("enabled" => true, "transcription" => "cloud"),
      provider: "gemini_transcribe")
    post @path, params: { source_ids: [ DriveItem.order(:id).last.id ], submission_id: SecureRandom.uuid, organize: true }, as: :json
    lease = AiMaterials::WorkerJobs.new.claim
    [ [ [ [ 0, 1200 ] ] ], [ [ [ 500, 600 ], [ 550, 700 ] ] ], [] ].each do |recognition|
      response = post_part(lease, "complete", [ [ 0, 1000 ] ], recognition: recognition)
      assert_equal 422, response.status, recognition.inspect
    end
    # 範囲は合っていても、計画した要求が区間の外を指せば公開しない。
    [ nil, [ { "duration_ms" => 600, "parts" => [ { "start_ms" => 0, "end_ms" => 600, "source_start_ms" => 900, "source_end_ms" => 1500 } ] } ] ].each do |batches|
      response = post_part(lease, "complete", [ [ 0, 1000 ] ], recognition: [ [ [ 0, 1000 ] ] ], transcription_batches: batches)
      assert_equal 422, response.status, batches.inspect
    end
    # 範囲の間の無音は、元音声が 250ms 以上途切れるところ（ここでは 500〜900）に、元の間隔だけ。
    recognition = [ [ [ 0, 300 ], [ 400, 500 ], [ 900, 1000 ] ] ]
    plan = ->(second, third) {
      [ { "duration_ms" => third + 100, "parts" => [ { "start_ms" => 0, "end_ms" => 300, "source_start_ms" => 0, "source_end_ms" => 300 },
        { "start_ms" => second, "end_ms" => second + 100, "source_start_ms" => 400, "source_end_ms" => 500 },
        { "start_ms" => third, "end_ms" => third + 100, "source_start_ms" => 900, "source_end_ms" => 1000 } ] } ]
    }
    [ plan.call(550, 650), plan.call(300, 500), plan.call(300, 700), plan.call(300, 801), plan.call(300, 1_400) ].each do |batches|
      response = post_part(lease, "complete", [ [ 0, 1000 ] ], recognition: recognition, transcription_batches: batches)
      assert_equal 422, response.status, batches.inspect
    end
    assert_empty AiAudioJob.find(lease[:id]).ai_audio_segments
    response = post_part(lease, "complete", [ [ 0, 1000 ] ], recognition: recognition, transcription_batches: plan.call(300, 800))
    assert_equal 200, response.status, response.body
    assert_equal [ [ 0, 300 ], [ 300, 400 ], [ 800, 900 ] ],
      AiAudioJob.find(lease[:id]).ai_audio_transcription_batches.sole.parts.map { |part| part.values_at("start_ms", "end_ms") }
  end

  test "端末で文字起こしするジョブの分割には AI認識用の値を渡さない" do
    create_audio!(organization: @organization)
    configure_ai!(@organization, AiMaterials::ProcessingOptions::DEFAULTS.merge("enabled" => true, "transcription" => "browser"))
    post @path, params: { source_ids: [ DriveItem.order(:id).last.id ], submission_id: SecureRandom.uuid, organize: true }, as: :json
    refute AiMaterials::WorkerJobs.new.claim.fetch(:split_options).key?("recognition_before_ms")
  end

  test "Whisper の文字起こしも AI認識用の範囲だけを送り、利用量もその長さで見積もる" do
    create_audio!(organization: @organization)
    configure_ai!(@organization, AiMaterials::ProcessingOptions::DEFAULTS.merge("enabled" => true, "transcription" => "cloud"),
      provider: "whisper")
    post @path, params: { source_ids: [ DriveItem.order(:id).last.id ], submission_id: SecureRandom.uuid, organize: true }, as: :json
    lease = AiMaterials::WorkerJobs.new.claim
    assert_equal [ 150, 250 ], lease.fetch(:split_options).values_at("recognition_before_ms", "recognition_after_ms")
    response = post_part(lease, "complete", [ [ 0, 1000 ], [ 1500, 2000 ] ], recognition: [ [ [ 100, 300 ], [ 600, 900 ] ], nil ].compact)
    assert_equal 422, response.status, "範囲は区間ごとに必要"
    response = post_part(lease, "complete", [ [ 0, 1000 ], [ 1500, 2000 ] ], recognition: [ [ [ 100, 300 ], [ 600, 900 ] ], [ [ 0, 500 ] ] ])
    assert_equal 200, response.status, response.body

    claims = 2.times.map { AiMaterials::AnalysisWorker.new.claim }
    assert_equal [ [ [ 100, 300 ], [ 600, 900 ] ], [ [ 0, 500 ] ] ], claims.map { |claim| claim[:recognition_ranges] }
    analysis = AiAudioAnalysis.find(claims.first[:id])
    assert_equal AiMaterials::UsageMeasure.whisper(500), AiMaterials::UsageBudget.new.send(:estimate, analysis, "transcription")
  end

  test "現在のフォルダに分割した素材と元ファイルをAI命名し、既存ファイルとの衝突を回避する" do
    migration = ENV.fetch("MITSUBACHI_COLLECTION_SCHEMA_SQL", Rails.root.join("../mitsubachi-go/internal/adapters/collectiondb/migrations/0001_collection_reviews.sql"))
    skip "Go の全体補正スキーマを MITSUBACHI_COLLECTION_SCHEMA_SQL で指定してください" unless File.file?(migration)

    connection = ApplicationRecord.connection
    connection.execute(File.read(migration))
    configure_ai!(@organization, { "enabled" => true, "gemini" => true, "transcription" => "browser" })
    segment = create_analysis_segment!
    job = segment.ai_audio_job
    source = job.source
    parent = @organization.drive_items.create!(name: "現在のフォルダ", owner_user: @actor, item_type: :directory)
    source.update!(parent: parent)
    segment.drive_item.update!(parent: parent)
    job.update!(destination: parent, output_folder: nil, processing_options: { "gemini" => true, "transcription" => "browser", "folder_mode" => "none" })
    conflicts = [ [ "録音タイトル", "wav" ], [ "001-素材タイトル", "mp3" ] ].map do |name, extension|
      @organization.drive_items.create!(name: name, extension: extension, parent: parent, owner_user: @actor,
        item_type: :file, storage_key: "#{SecureRandom.uuid}.#{extension}")
    end
    segment.create_ai_audio_analysis!(transcription_state: "succeeded", transcription_method: "browser",
      source_sha256: segment.drive_item.file_hash, transcription: "到着です。", summary_state: "succeeded",
      summary: { corrected_transcription: "到着です。" })
    AiMaterials::CollectionReview.enqueue(job)
    token = "b" * 64
    connection.execute("UPDATE ai_audio_collection_reviews SET state='running', lease_token='#{token}', lease_expires_at=now()+interval '5 minutes'")
    review = AiMaterials::CollectionReview.new
    input = review.input(job.id, token)
    plan = { folder_title: "録音タイトル", items: [ { id: segment.id, title: "素材タイトル", text: "到着です。" } ] }
    connection.execute("UPDATE ai_audio_collection_reviews SET state='applying', input=#{connection.quote(input.to_json)}, result=#{connection.quote(plan.to_json)}")
    original = source.attributes.slice("id", "parent_id", "extension", "storage_key", "file_hash")
    assert_no_difference "DriveItem.count" do
      review.apply(job.id, token)
      assert_raises(AiMaterials::CollectionReview::Unavailable) { review.apply(job.id, token) }
    end
    assert_equal "録音タイトル (1)", source.reload.name
    assert_equal "001-素材タイトル (1)", segment.drive_item.reload.name
    assert_equal [ "録音タイトル", "001-素材タイトル" ], conflicts.map { |item| item.reload.name }
    assert_equal parent.id, segment.drive_item.parent_id
    assert_equal original, source.attributes.slice(*original.keys)
    assert_equal wav, source.absolute_storage_path.binread
  end

  test "明示保存形式の分割素材は元ファイルの横に作り、再試行時は続きから生成する" do
    destination = @organization.drive_items.create!(name: "録音先", owner_user: @actor, item_type: :directory)
    source = create_audio!(organization: @organization)
    source.update!(parent: destination, name: "録音")
    original = source.attributes.slice("id", "name", "parent_id", "storage_key", "file_hash")
    settings = { scope: "split", mode: nil, model: nil, folder_mode: "none" }
    post @path, params: { source_ids: [ source.id ], destination_id: destination.id, submission_id: SecureRandom.uuid, organize: true, settings: settings }, as: :json
    assert_response :accepted
    job = AiAudioJob.find(response.parsed_body.dig("data", 0, "id"))
    assert_nil job.output_folder_id
    worker = AiMaterials::WorkerJobs.new
    lease = worker.claim
    assert_equal 200, post_part(lease, "segments", [ [ 0, 1000 ] ], offset: 0).status
    worker.fail(job_id: job.id, token: lease[:lease_token])
    job.reload.update!(state: "queued", error_code: nil)
    lease = worker.claim
    assert_equal 1, lease[:published_segments]
    assert_equal 200, post_part(lease, "complete", [ [ 1000, 2000 ] ], offset: 1).status
    assert_equal [ destination.id, destination.id ], job.ai_audio_segments.map { |segment| segment.drive_item.parent_id }
    assert_nil job.reload.output_folder_id
    assert_equal original, source.reload.attributes.slice(*original.keys)
    assert_equal wav, source.absolute_storage_path.binread
  end

  test "フォルダだけの操作は元ファイルごとに独立し、同じ送信IDで重複作成しない" do
    parent = @organization.drive_items.create!(name: "録音先", owner_user: @actor, item_type: :directory)
    sources = Array.new(2) { create_audio!(organization: @organization) }
    sources.each_with_index { |source, index| source.update!(name: "録音#{index}", parent: parent) }
    existing = @organization.drive_items.create!(name: "録音0", parent: parent, owner_user: @actor, item_type: :directory)
    params = { source_ids: sources.map(&:id), destination_id: parent.id, submission_id: SecureRandom.uuid, organize: true,
      settings: { scope: "split", mode: nil, model: nil, naming_only: true, folder_mode: "original" } }
    assert_difference "DriveItem.count", 2 do
      post @path, params: params, as: :json
      assert_response :accepted
    end
    jobs = AiAudioJob.where(id: response.parsed_body.fetch("data").pluck("id")).order(:source_id).to_a
    assert jobs.all?(&:state_completed?)
    assert_equal 2, jobs.map(&:output_folder_id).uniq.size
    assert_not_equal existing.id, jobs.first.output_folder_id
    assert_not_equal existing.name, jobs.first.output_folder.name
    jobs.zip(sources).each do |job, source|
      assert_equal job.output_folder_id, source.reload.parent_id
      assert_equal parent.id, job.output_folder.parent_id
      assert_equal 0, job.ai_audio_segments.count
      assert_equal wav, source.absolute_storage_path.binread
    end
    assert_no_difference [ "DriveItem.count", "AiAudioJob.count" ] do
      post @path, params: params, as: :json
      assert_response :accepted
    end
  end

  test "命名のみは元ファイルを分割・移動せず、範囲ごとに文字起こしして元ファイルだけを改名する" do
    naming_only_review(keep_names: false)
  end

  test "名前の維持を指定した命名のみは、全体補正の結果を保存しても元ファイル名を変えない" do
    naming_only_review(keep_names: true)
  end

  test "分割なしでAIフォルダ命名だけを行い元ファイル名を保持する" do
    naming_only_review(keep_names: true, folder_mode: "ai")
  end

  test "分割なしでAIファイル命名だけを行い元ファイル名のフォルダを保持する" do
    naming_only_review(keep_names: false, folder_mode: "original")
  end

  test "元ファイル維持は分割のみと組み合わせず、保存先や区間のファイルを受け取らない" do
    migration = ENV.fetch("MITSUBACHI_COLLECTION_SCHEMA_SQL") do
      Rails.root.join("../mitsubachi-go/internal/adapters/collectiondb/migrations/0001_collection_reviews.sql")
    end
    skip "Go の全体補正スキーマを MITSUBACHI_COLLECTION_SCHEMA_SQL で指定してください" unless File.file?(migration)

    ApplicationRecord.connection.execute(File.read(migration))
    source = create_audio!(organization: @organization)
    destination = @organization.drive_items.create!(name: "保存先", owner_user: @actor, item_type: :directory)
    configure_ai!(@organization, AiMaterials::ProcessingOptions::DEFAULTS.merge("enabled" => true, "transcription" => "cloud", "gemini" => true),
      provider: "gemini_transcribe")
    [
      [ { scope: "split", mode: nil, model: nil, naming_only: true }, nil ],
      [ { scope: "full", mode: "server", model: "auto", naming_only: true }, destination.id ],
      [ { scope: "full", mode: "server", model: "auto", naming_only: "yes" }, nil ],
      [ { scope: "transcription", mode: "server", model: "auto", naming_only: true, keep_names: true }, nil ],
      [ { scope: "split", mode: nil, model: nil, keep_names: true }, nil ],
      [ { scope: "full", mode: "server", model: "auto", naming_only: true, keep_names: "yes" }, nil ]
    ].each do |settings, destination_id|
      post @path, params: { source_ids: [ source.id ], submission_id: SecureRandom.uuid, organize: true, settings: settings,
        destination_id: destination_id }.compact, as: :json
      assert_response :unprocessable_content, settings.inspect
    end

    post @path, params: { source_ids: [ source.id ], submission_id: SecureRandom.uuid, organize: true,
      settings: { scope: "full", mode: "server", model: "auto", naming_only: true } }, as: :json
    assert_response :accepted
    lease = AiMaterials::WorkerJobs.new.claim
    assert_no_difference "DriveItem.count" do
      response = post_part(lease, "complete", [ [ 0, 1000 ] ])
      assert_equal 422, response.status
    end
    assert_empty AiAudioJob.find(lease[:id]).ai_audio_segments
  end

  test "元ファイル維持でブラウザ発話検出と文字起こしのみを実行できる" do
    migration = Pathname.new(ENV.fetch("MITSUBACHI_COLLECTION_SCHEMA_SQL", Rails.root.join("../mitsubachi-go/internal/adapters/collectiondb/migrations/0001_collection_reviews.sql"))).dirname.join("0002_browser_audio_runs.sql")
    skip "Go のブラウザ処理スキーマが必要です" unless File.file?(migration)
    ApplicationRecord.connection.execute(File.read(migration))
    configure_ai!(@organization, AiMaterials::ProcessingOptions::DEFAULTS.merge("enabled" => true, "detection" => "browser_vad", "transcription" => "cloud"), provider: "whisper")
    source = create_audio!(organization: @organization)
    source.update!(file_hash: Digest::SHA256.hexdigest(wav))
    before = source.attributes.slice("id", "name", "parent_id", "storage_key", "file_hash")
    token = SecureRandom.uuid
    assert_no_difference "DriveItem.count" do
      post @path, params: { source_ids: [ source.id ], submission_id: SecureRandom.uuid, organize: true, browser_lease: token,
        settings: { scope: "transcription", mode: "server", model: "auto", naming_only: true } }, as: :json
      assert_response :accepted
      job = AiAudioJob.find(response.parsed_body.dig("data", 0, "id"))
      assert job.naming_only?
      assert_nil job.output_folder_id
      vad = { schema_version: 1, method: "browser", model: "silero-vad-legacy", duration_ms: 1000, speech_ms: 800,
        segment_count: 1, segments: [ [ 100, 900 ] ], source_sha256: source.file_hash }
      post "#{@path}/#{job.id}/complete_browser_vad", params: { browser_lease: token, browser_vad: vad }, as: :json
      assert_response :accepted
      lease = AiMaterials::WorkerJobs.new.claim
      assert_equal job.id, lease.fetch(:id)
      assert_equal 200, post_part(lease, "complete", [ [ 100, 900 ] ], files: false).status
      assert_equal source.id, job.ai_audio_segments.sole.drive_item_id
    end
    assert_equal before, source.reload.attributes.slice(*before.keys)
  end

  test "命名のみの Whisper の文字起こしは元ファイルの範囲を読む" do
    migration = ENV.fetch("MITSUBACHI_COLLECTION_SCHEMA_SQL") do
      Rails.root.join("../mitsubachi-go/internal/adapters/collectiondb/migrations/0001_collection_reviews.sql")
    end
    skip "Go の全体補正スキーマを MITSUBACHI_COLLECTION_SCHEMA_SQL で指定してください" unless File.file?(migration)

    ApplicationRecord.connection.execute(File.read(migration))
    source = create_audio!(organization: @organization)
    source.update!(file_hash: Digest::SHA256.hexdigest(wav))
    configure_ai!(@organization, AiMaterials::ProcessingOptions::DEFAULTS.merge("enabled" => true, "transcription" => "cloud", "gemini" => true),
      provider: "whisper")
    post @path, params: { source_ids: [ source.id ], submission_id: SecureRandom.uuid, organize: true,
      settings: { scope: "full", mode: "server", model: "auto", naming_only: true } }, as: :json
    assert_response :accepted
    lease = AiMaterials::WorkerJobs.new.claim
    assert lease.fetch(:split_options).key?("recognition_before_ms")
    response = post_part(lease, "complete", [ [ 0, 900 ], [ 1200, 2000 ] ], files: false,
      metrics: { source_duration_ms: 2500, detection: "silence", detect_ms: 30, encode_ms: 0 })
    assert_equal 200, response.status, response.body
    # 命名のみの素材出力用区間は、素材を作っていない比較用の長さ。
    split = AiAuditEvent.find_by!(audio_job_id: lease[:id], operation: "split", event: "completed").details
    assert_equal [ "comparison", 2500, 1700, 2 ], split.values_at("material_kind", "source_duration_ms", "material_ms", "material_count")
    # 圧縮が動かなかったときは発話検出の段階だけ。
    assert_equal [ [], 1700, 0 ], split.values_at("compression_stages", "vad_recognition_ms", "vad_removed_ms")
    assert_nil split["pauses_removed_ms"]

    claims = 2.times.map { AiMaterials::AnalysisWorker.new.claim }
    assert_equal [ [ source.absolute_storage_path.to_s, 900, 0 ], [ source.absolute_storage_path.to_s, 800, 1200 ] ],
      claims.map { |claim| claim.values_at(:source_path, :duration_ms, :source_start_ms) }
    # 範囲を送らない Go（旧版）からの区間は、区間全体を読む。
    assert claims.none? { |claim| claim.key?(:recognition_ranges) }
  end

  private

  def naming_only_review(keep_names:, folder_mode: nil)
    migration = ENV.fetch("MITSUBACHI_COLLECTION_SCHEMA_SQL") do
      Rails.root.join("../mitsubachi-go/internal/adapters/collectiondb/migrations/0001_collection_reviews.sql")
    end
    skip "Go の全体補正スキーマを MITSUBACHI_COLLECTION_SCHEMA_SQL で指定してください" unless File.file?(migration)

    connection = ApplicationRecord.connection
    connection.execute(File.read(migration))
    folder = @organization.drive_items.create!(name: "録音", owner_user: @actor, item_type: :directory)
    source = create_audio!(organization: @organization)
    source.update!(parent: folder, name: "REC0001", file_hash: Digest::SHA256.hexdigest(wav))
    original = source.attributes.slice("id", "parent_id", "extension", "storage_key", "file_hash")
    configure_ai!(@organization, AiMaterials::ProcessingOptions::DEFAULTS.merge("enabled" => true, "transcription" => "cloud", "gemini" => true),
      provider: "gemini_transcribe")
    settings = { scope: "full", mode: "server", model: "auto", routing: false, naming_only: true, keep_names: keep_names }
    settings[:folder_mode] = folder_mode if folder_mode
    assert_difference "DriveItem.count", folder_mode ? 1 : 0 do
      post @path, params: { source_ids: [ source.id ], destination_id: folder_mode ? folder.id : nil, submission_id: SecureRandom.uuid, organize: true, settings: settings }, as: :json
      assert_response :accepted
    end
    job = AiAudioJob.find(response.parsed_body.dig("data", 0, "id"))
    assert job.naming_only?
    assert_equal true, response.parsed_body.dig("data", 0, "processing_options", "naming_only")
    assert_equal keep_names, job.keep_names?
    if keep_names
      assert_equal true, response.parsed_body.dig("data", 0, "processing_options", "keep_names")
    else
      assert_nil response.parsed_body.dig("data", 0, "processing_options", "keep_names")
    end
    if folder_mode
      assert_equal folder.id, job.destination_id
      assert_equal "REC0001", job.output_folder.name
      assert_equal job.output_folder_id, source.reload.parent_id
      original["parent_id"] = job.output_folder_id
    else
      assert_nil job.output_folder_id
      assert_nil job.destination_id
      assert_equal [ folder.id, "REC0001" ], source.reload.values_at(:parent_id, :name)
    end

    lease = AiMaterials::WorkerJobs.new.claim
    assert_equal true, lease.dig(:split_options, "naming_only")
    assert_no_difference "DriveItem.count" do
      response = post_part(lease, "complete", [ [ 0, 4000 ], [ 5000, 6000 ] ],
        recognition: [ [ [ 200, 1000 ], [ 2500, 3500 ] ], [ [ 0, 1000 ] ] ], files: false,
        transcription_batches: [ { "duration_ms" => 2800, "parts" => [
        { "start_ms" => 0, "end_ms" => 800, "source_start_ms" => 200, "source_end_ms" => 1000 },
        { "start_ms" => 800, "end_ms" => 1800, "source_start_ms" => 2500, "source_end_ms" => 3500 },
        { "start_ms" => 1800, "end_ms" => 2800, "source_start_ms" => 5000, "source_end_ms" => 6000 } ] } ])
      assert_equal 200, response.status, response.body
    end
    first, second = job.ai_audio_segments.order(:position).to_a
    assert_equal [ source.id, source.id ], [ first.drive_item_id, second.drive_item_id ]
    assert_equal [ 0, 5000 ], [ first.item_start_ms, second.item_start_ms ]

    scheduler = AiMaterials::BatchTranscription.new
    batch = scheduler.claim
    assert_equal [ [ 200, 1000 ], [ 2500, 3500 ], [ 5000, 6000 ] ],
      batch.fetch(:parts).map { |part| part.values_at("source_start_ms", "source_end_ms") }
    assert_equal source.absolute_storage_path.to_s, batch.fetch(:source_path)
    scheduler.permit(batch.fetch(:id), batch.fetch(:lease_token))
    result = go_result(batch, texts: %w[まもなく 新得です お忘れ物のないように])
    scheduler.complete(batch.fetch(:id), batch.fetch(:lease_token), result.merge("request_count" => 1))
    words = job_words(job.id).group_by(&:ai_audio_segment_id).transform_values { |list| list.map { |word| [ word.start_ms, word.end_ms ] } }
    assert_equal({ first.id => [ [ 300, 700 ], [ 2600, 3000 ] ], second.id => [ [ 5100, 5500 ] ] }, words)
    [ first, second ].each do |segment|
      segment.ai_audio_analysis.update!(summary_state: "succeeded", summary: { "summary" => "案内", "corrected_transcription" => segment.ai_audio_analysis.transcription })
    end

    token = "b" * 64
    connection.execute("UPDATE ai_audio_collection_reviews SET state='running', lease_token='#{token}', lease_expires_at=now()+interval '5 minutes' WHERE audio_job_id = #{job.id}")
    review = AiMaterials::CollectionReview.new
    input = review.input(job.id, token)
    assert_equal "REC0001", input.fetch(:folder_name)
    assert_equal [ first.id, second.id ], input.fetch(:items).pluck(:id)
    plan = { folder_title: "新得 到着案内", document_summary: "到着案内と忘れ物への注意です。", items: [ { id: first.id, title: "到着", text: nil }, { id: second.id, title: "忘れ物", text: nil } ] }
    connection.execute("UPDATE ai_audio_collection_reviews SET state='applying', lease_token='#{token}', lease_expires_at=now()+interval '5 minutes', input=#{connection.quote(input.to_json)}, result=#{connection.quote(plan.to_json)} WHERE audio_job_id = #{job.id}")
    assert_no_difference "DriveItem.count" do
      review.apply(job.id, token)
    end
    source.reload
    assert_equal(folder_mode == "ai" ? "新得 到着案内" : "REC0001", job.output_folder.reload.name) if folder_mode
    assert_equal keep_names ? "REC0001" : "新得 到着案内", source.name
    assert_equal original, source.attributes.slice("id", "parent_id", "extension", "storage_key", "file_hash")
    assert_equal wav, source.absolute_storage_path.binread
    expected = { "source_id" => source.id, "naming_only" => true, "segment_count" => 2, "corrected_count" => 0, "source_renamed" => !keep_names }
    expected["keep_names"] = true if keep_names
    naming = { "source" => ("renamed" unless keep_names), "folder" => ("renamed" if folder_mode == "ai") }.compact
    expected["naming"] = naming if naming.any?
    assert_equal(expected,
      AiAuditEvent.where(audio_job_id: job.id, event: "completed", operation: "collection_review").sole.details)

    drive_path = "/api/v1/organizations/#{@organization.id}/drive_items/#{source.id}"
    get "#{drive_path}/ai_analysis"
    assert_response :ok
    assert_equal "まもなく新得です\nお忘れ物のないように", response.parsed_body.dig("data", "transcription")
    assert_equal "succeeded", response.parsed_body.dig("data", "transcription_state")
    assert_equal "到着案内と忘れ物への注意です。", response.parsed_body.dig("data", "summary", "summary")
    get "#{drive_path}/audio_split_relations"
    assert_response :ok
    assert_equal [], response.parsed_body.dig("data", "runs")
    assert_nil response.parsed_body.dig("data", "source")
  end

  def job_words(job_id)
    AiAudioTranscriptWord.where(ai_audio_job_id: job_id).order(:origin_ms, :position).to_a
  end

  def post_part(lease, action, intervals, offset: nil, recognition: nil, files: true, metrics: nil, transcription_batches: nil)
    rack_app, = Rack::Builder.parse_file(Rails.root.join("config/ai_internal.ru").to_s)
    internal = Rack::Test::Session.new(Rack::MockSession.new(rack_app))
    internal.header("X-AI-Lease", lease[:lease_token])
    files_given = files
    files = intervals.map do
      mp3 = Tempfile.new([ "segment", ".mp3" ], binmode: true)
      mp3.write("ID3\x03\x00\x00\x00\x00\x00\x00".b)
      mp3.flush
      Rack::Test::UploadedFile.new(mp3.path, "audio/mpeg")
    end
    body = { intervals: intervals.to_json }
    body[:files] = files if files_given
    body[:offset] = offset.to_s unless offset.nil?
    body[:recognition] = recognition.to_json unless recognition.nil?
    body[:metrics] = metrics.to_json unless metrics.nil?
    body[:transcription_batches] = transcription_batches.to_json unless transcription_batches.nil?
    internal.post("/internal/ai/v1/audio_jobs/#{lease[:id]}/#{action}", body)
    AiAudioSegment.joins(:ai_audio_job).where(ai_audio_job_id: lease[:id]).find_each { |segment| @saved_paths << segment.drive_item.absolute_storage_path }
    internal.last_response
  end

  # 「心得」を「新得」に補正した文と、補正の無い文を持つ文字起こし。
  def create_corrected_transcript!
    segment = create_analysis_segment!
    job = segment.ai_audio_job
    job.source.update!(file_hash: "a" * 64)
    job.update!(processing_options: { "naming_only" => true }, source_sha256: "a" * 64, source_duration_ms: 10_000)
    segment.update!(drive_item: job.source, start_ms: 0, end_ms: 10_000)
    texts = [ "次は", "心得", "です。", "Next", " stop", "です。" ]
    analysis = segment.create_ai_audio_analysis!(source_sha256: "a" * 64, transcription_state: "succeeded",
      transcription: "次は心得です。Next stopです。",
      transcription_segments: texts.each_with_index.map { |text, index| { "start" => index, "end" => index + 0.5, "text" => text } })
    store_words!(analysis)
    AiMaterials::TranscriptCorrections.correct!(analysis, "次は新得です。Next stopです。")
    AiMaterials::TranscriptSentences.rebuild!(job)
    job
  end

  # 確定した全体補正が、意思決定モデルの判断を経たかどうか。
  def decide_proper_nouns!(job, decided: true)
    connection = ApplicationRecord.connection
    unless connection.data_source_exists?("ai_audio_collection_reviews")
      connection.execute("CREATE TABLE ai_audio_collection_reviews (audio_job_id bigint PRIMARY KEY, state text, error_code text, result jsonb)")
    end
    result = { items: [], **(decided ? { proper_nouns_decided: true } : {}) }
    connection.execute(<<~SQL)
      INSERT INTO ai_audio_collection_reviews (audio_job_id, state, result) VALUES (#{job.id}, 'succeeded', #{connection.quote(result.to_json)})
      ON CONFLICT (audio_job_id) DO UPDATE SET result = EXCLUDED.result
    SQL
  end

  def create_analysis_segment!
    original = create_audio!(organization: @organization)
    folder = @organization.drive_items.create!(name: "分割済み", owner_user: @actor, item_type: :directory)
    item = @organization.drive_items.create!(name: "segment_001", owner_user: @actor, item_type: :file,
      parent: folder, extension: "mp3", storage_key: "#{SecureRandom.uuid}.mp3", content_type: "audio/mpeg", file_hash: "b" * 64)
    job = AiAudioJob.create!(organization: @organization, organization_membership: @membership,
      source: original, output_folder: folder, submission_id: SecureRandom.uuid, state: "completed")
    job.ai_audio_segments.create!(drive_item: item, position: 1, start_ms: 0, end_ms: 1000)
  end

  def create_audio!(organization:, content: wav)
    file = organization.drive_items.create!(name: SecureRandom.hex(8), owner_user: @actor, item_type: :file,
                                          extension: "wav", storage_key: "#{SecureRandom.uuid}.wav", content_type: "audio/wav",
                                          file_hash: Digest::SHA256.hexdigest(content))
    path = file.absolute_storage_path
    FileUtils.mkdir_p(path.dirname)
    path.binwrite(content)
    @saved_paths << path
    file
  end

  def export_origin
    AiMaterials::TranscriptExport::Origin.new(remote_ip: "127.0.0.1", user_agent: "Rails Test", request_id: "export")
  end

  def wav(bytes = 160)
    samples = "\0" * bytes
    "RIFF" + [ 36 + samples.bytesize ].pack("V") + "WAVEfmt " +
      [ 16, 1, 1, 8000, 16000, 2, 16 ].pack("VvvVVvv") + "data" + [ samples.bytesize ].pack("V") + samples
  end
end
