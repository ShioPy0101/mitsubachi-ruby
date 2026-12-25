require "test_helper"

class AiMaterials::TranscriptSearchTest < ActiveSupport::TestCase
  setup do
    @user = users(:one)
    @organization = organizations(:one)
    @membership = @user.active_membership_for(@organization)
    @source = create_file("録音")
  end

  test "日本語の1文字・2文字の部分一致と、大文字小文字を区別しない英字を検索する" do
    transcribe(naming_job, [ 0, 10_000 ], [ [ 0, 2_000, "次は渋谷です。" ], [ 3_000, 5_000, "Next Stop Shibuya." ] ])

    assert_equal [ "次は渋谷です。" ], texts("谷")
    assert_equal [ "次は渋谷です。" ], texts("渋谷")
    assert_equal [ "Next Stop Shibuya." ], texts("next stop")
    assert_empty texts("新宿")
    assert_empty texts(" ")
  end

  test "LIKEの記号を文字として扱う" do
    transcribe(naming_job, [ 0, 10_000 ], [ [ 0, 2_000, "達成率は100%です。" ], [ 3_000, 5_000, "達成率は100点です。" ] ])

    assert_equal [ "達成率は100%です。" ], texts("100%")
    assert_empty texts("1_0")
    assert_empty texts("\\")
  end

  test "人の編集の最新だけを検索し、過去のリビジョンとAIの本文には一致しない" do
    job = naming_job
    transcribe(job, [ 0, 10_000 ], [ [ 0, 2_000, "次は心得です。" ], [ 3_000, 5_000, "終点です。" ] ])
    revise(job, "心得", "次は信徳です。")
    revise(job, "信徳", "次は新得です。")

    assert_equal [ "次は新得です。" ], texts("新得")
    assert_empty texts("心得")
    assert_empty texts("信徳")
    assert_equal [ "終点です。" ], texts("終点")

    # 文章区間が作り直されて ID が変わっても、同じ語の範囲の編集は残る。
    AiMaterials::TranscriptSentences.rebuild!(job)
    assert_equal [ "次は新得です。" ], texts("新得")
    revise(job, "新得", nil, restore: 0)
    assert_equal [ "次は心得です。" ], texts("心得")
    assert_empty texts("新得")
  end

  test "語の範囲が今の文章区間と一致しない編集は、検索にもプレビューにも使わない" do
    job = naming_job
    transcribe(job, [ 0, 10_000 ], [ [ 0, 1_000, "次は" ], [ 1_000, 2_000, "心得です。" ] ])
    revise(job, "心得", "次は新得です。")
    first = job.ai_audio_transcript_words.order(:position).first
    AiAudioTranscriptEdit.where(ai_audio_job_id: job.id).update_all(last_word_id: first.id)

    assert_empty texts("新得")
    assert_equal [ "次は心得です。" ], texts("心得")
    assert_equal [ "次は心得です。" ], AiMaterials::TranscriptQuery.new(organization: @organization, source: @source).sentences(job).pluck(:text)
  end

  test "補正前の生出力と文章生成モデルの途中の本文には一致しない" do
    job = naming_job
    analysis = transcribe(job, [ 0, 10_000 ], [ [ 0, 1_000, "次は" ], [ 1_000, 2_000, "心得" ], [ 2_000, 3_000, "です。" ] ])
    analysis.update!(text_model_transcription: "次は信徳です。")
    AiMaterials::TranscriptCorrections.correct!(analysis, "次は新得です。")
    AiMaterials::TranscriptSentences.rebuild!(job)

    assert_equal [ "次は新得です。" ], texts("新得")
    assert_empty texts("心得")
    assert_empty texts("信徳")
  end

  test "命名のみの録音は元ファイルの中の位置をそのまま返す" do
    transcribe(naming_job, [ 60_000, 90_000 ], [ [ 5_000, 7_000, "次は渋谷です。" ] ])

    assert_equal [ [ @source.id, [ [ 65_000, 67_000 ] ] ] ], positions("渋谷")
  end

  test "分割した素材は素材の先頭からの位置を返し、元音声も独立して一致する" do
    job = split_job
    first = create_file("素材1")
    second = create_file("素材2")
    transcribe(job, [ 60_000, 90_000 ], [ [ 5_000, 7_000, "次は渋谷です。" ] ], item: first, position: 1)
    transcribe(job, [ 90_000, 120_000 ], [ [ 1_000, 2_000, "次は恵比寿です。" ] ], item: second, position: 2)

    assert_equal [ [ first.id, [ [ 5_000, 7_000 ] ] ], [ @source.id, [ [ 65_000, 67_000 ] ] ] ].sort, positions("渋谷").sort
    assert_equal [ [ second.id, [ [ 1_000, 2_000 ] ] ], [ @source.id, [ [ 91_000, 92_000 ] ] ] ].sort, positions("恵比寿").sort

    # 元音声がゴミ箱にあっても、素材は検索できる。
    @source.update!(deleted_at: Time.current)
    assert_equal [ first.id ], positions("渋谷").map(&:first)
  end

  test "素材の境目をまたぐ文章は、重なるどの素材でも一致する" do
    job = split_job
    first = create_file("素材1")
    second = create_file("素材2")
    transcribe(job, [ 0, 10_000 ], [ [ 8_000, 10_000, "次は" ] ], item: first, position: 1)
    transcribe(job, [ 10_000, 20_000 ], [ [ 0, 3_000, "渋谷です。" ] ], item: second, position: 2)
    assert_equal "次は渋谷です。", job.ai_audio_transcript_sentences.sole.text

    assert_equal [ [ first.id, [ [ 8_000, 10_000 ] ] ], [ second.id, [ [ 0, 3_000 ] ] ], [ @source.id, [ [ 8_000, 13_000 ] ] ] ].sort,
      positions("次は渋谷").sort
  end

  test "検索結果は、元音声と素材のプレビューが表示する文章と一致する" do
    job = split_job
    item = create_file("素材1")
    transcribe(job, [ 60_000, 90_000 ], [ [ 5_000, 7_000, "次は心得です。" ], [ 9_000, 9_000, "はい。" ] ], item: item, position: 1)
    revise(job, "心得", "次は新得です。")
    segment = job.ai_audio_segments.sole
    keys = %i[start_ms end_ms text precise]

    preview = AiMaterials::TranscriptQuery.file_sentences(segment)
    assert_equal [ [ 5_000, 7_000, "次は新得です。", 1 ], [ 9_000, 9_000, "はい。", 0 ] ],
      preview.map { |sentence| sentence.values_at(:start_ms, :end_ms, :text, :revision) }
    assert_equal preview.map { |sentence| sentence.slice(*keys) }, search("。", items: DriveItem.where(organization: @organization, id: item.id)).matches(page: 1).rows
    source = AiMaterials::TranscriptQuery.new(organization: @organization, source: @source).sentences(job)
    assert_equal source.map { |sentence| sentence.slice(*keys) }, search("。", items: DriveItem.where(organization: @organization, id: @source.id)).matches(page: 1).rows
  end

  test "同じファイルを文字起こしし直したら、最新の録音だけを検索する" do
    transcribe(naming_job, [ 0, 10_000 ], [ [ 0, 2_000, "古い渋谷。" ] ])
    transcribe(naming_job, [ 0, 10_000 ], [ [ 0, 2_000, "新しい渋谷。" ] ])

    assert_equal [ "新しい渋谷。" ], texts("渋谷")
    assert_empty texts("古い")
  end

  test "文字起こし・補正の途中の録音は対象にせず、補正に失敗した録音は対象にする" do
    analysis = transcribe(naming_job, [ 0, 10_000 ], [ [ 0, 2_000, "次は渋谷です。" ] ])
    %w[queued running].each do |state|
      analysis.update!(summary_state: state)
      assert_empty texts("渋谷"), state
    end
    analysis.update!(summary_state: "failed")
    assert_equal [ "次は渋谷です。" ], texts("渋谷")
    analysis.ai_audio_segment.ai_audio_job.update!(state: "running")
    assert_empty texts("渋谷")
  end

  test "全体補正が終わるまで対象にせず、失敗したら表示中の本文を対象にする" do
    job = naming_job
    transcribe(job, [ 0, 10_000 ], [ [ 0, 2_000, "次は渋谷です。" ] ])
    connection = ApplicationRecord.connection
    connection.execute("CREATE TABLE ai_audio_collection_reviews (audio_job_id bigint PRIMARY KEY, state text)")
    connection.execute("INSERT INTO ai_audio_collection_reviews VALUES (#{job.id}, 'waiting')")
    { "waiting" => 0, "running" => 0, "applying" => 0, "failed" => 1, "succeeded" => 1 }.each do |state, count|
      connection.execute("UPDATE ai_audio_collection_reviews SET state = '#{state}'")
      assert_equal count, texts("渋谷").size, state
    end
  end

  test "一度も開かれていない移行前の録音は、文章区間を一括で作ると検索できる" do
    job = naming_job
    transcribe(job, [ 0, 10_000 ], [ [ 0, 2_000, "次は渋谷です。" ] ])
    AiAudioTranscriptSentence.where(ai_audio_job_id: job.id).delete_all
    assert_empty texts("渋谷")

    assert_equal 1, AiMaterials::TranscriptSentences.backfill!(dry_run: true)
    assert_empty texts("渋谷")
    assert_equal 1, AiMaterials::TranscriptSentences.backfill!(dry_run: false)
    assert_equal [ "次は渋谷です。" ], texts("渋谷")
    assert_equal 0, AiMaterials::TranscriptSentences.backfill!(dry_run: false)
  end

  test "ほかの組織の録音とゴミ箱のファイルには一致しない" do
    transcribe(naming_job, [ 0, 10_000 ], [ [ 0, 2_000, "次は渋谷です。" ] ])
    other = organizations(:two)
    assert_empty AiMaterials::TranscriptSearch.new(organization: other, items: other.drive_items.active.file, query: "渋谷").files(page: 1, per_page: 20).rows
    # items の絞り込みに誤りがあっても、組織の違う録音は返さない。
    assert_empty AiMaterials::TranscriptSearch.new(organization: other, items: @organization.drive_items.active.file, query: "渋谷").files(page: 1, per_page: 20).rows

    @source.update!(deleted_at: Time.current)
    assert_empty texts("渋谷")
  end

  test "ファイル単位でページを分け、最後のページより後でも全件数を返す" do
    3.times do |index|
      transcribe(naming_job(create_file("録音#{index}")), [ 0, 10_000 ], [ [ 0, 2_000, "次は渋谷です。" ] ])
    end
    names = ->(page) { search("渋谷").files(page: page, per_page: 2).rows.map { |row| DriveItem.find_by(organization: @organization, id: row[:drive_item_id]).name } }

    assert_equal [ [ "録音0", "録音1" ], [ "録音2" ], [] ], [ 1, 2, 3 ].map(&names)
    assert_equal [ 3, 3 ], [ 1, 9 ].map { |page| search("渋谷").files(page: page, per_page: 2).total_count }
  end

  test "一致箇所は1ファイル20件までを返し、残りも続きのページですべて読める" do
    transcribe(naming_job, [ 0, 100_000 ], Array.new(45) { |index| [ index * 2_000, index * 2_000 + 1_000, "#{index}番の渋谷。" ] })
    row = search("渋谷").files(page: 1, per_page: 20).rows.sole
    assert_equal [ 45, 20 ], [ row[:match_count], row[:matches].size ]

    pages = (1..4).map { |page| search("渋谷").matches(page: page) }
    assert_equal [ 20, 20, 5, 0 ], pages.map { |page| page.rows.size }
    assert_equal [ 45 ], pages.map(&:total_count).uniq
    assert_equal row[:matches], pages.first.rows
    assert_equal Array.new(45) { |index| "#{index}番の渋谷。" }, pages.flat_map(&:rows).pluck(:text)
  end

  private

  def search(query, items: @organization.drive_items.active.file)
    AiMaterials::TranscriptSearch.new(organization: @organization, items: items, query: query)
  end

  def texts(query)
    search(query).files(page: 1, per_page: 50).rows.flat_map { |row| row[:matches].pluck(:text) }
  end

  def positions(query)
    search(query).files(page: 1, per_page: 50).rows.map { |row| [ row[:drive_item_id], row[:matches].map { |match| match.values_at(:start_ms, :end_ms) } ] }
  end

  def create_file(name)
    @organization.drive_items.create!(name: name, extension: "mp3", item_type: :file, owner_user: @user,
      storage_key: "#{SecureRandom.uuid}.mp3", content_type: "audio/mpeg")
  end

  def naming_job(source = @source)
    split_job(source, "naming_only" => true)
  end

  def split_job(source = @source, options = {})
    AiAudioJob.create!(organization: @organization, organization_membership: @membership, source: source,
      submission_id: SecureRandom.uuid, state: "completed", processing_options: options.presence)
  end

  # range は元音声の上の区間、words の時刻は区間の先頭から（TranscriptWords.store_material! の入力と同じ）。
  def transcribe(job, range, words, item: job.source, position: 1)
    segment = job.ai_audio_segments.create!(drive_item: item, position: position, start_ms: range.first, end_ms: range.last)
    analysis = segment.create_ai_audio_analysis!(source_sha256: "a" * 64, transcription_state: "succeeded",
      transcription: words.map(&:last).join,
      transcription_segments: words.map { |from, to, text| { "start" => from / 1000.0, "end" => to / 1000.0, "text" => text } })
    AiMaterials::TranscriptWords.store_material!(analysis)
    AiMaterials::TranscriptSentences.rebuild!(job)
    analysis
  end

  def revise(job, current, text, restore: nil)
    found = AiMaterials::CurrentSentences.for(job).find { |sentence| sentence.current_text.include?(current) }
    AiMaterials::TranscriptRevisions.revise!(job: job, sentence: AiAudioTranscriptSentence.find(found.id), user: @user,
      base: found.current_revision, text: text, restore: restore)
  end
end
