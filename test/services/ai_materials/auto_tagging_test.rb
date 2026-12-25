require "test_helper"

# 全体補正の入力から反映までを通して、自動タグ付与を確かめる。
class AiMaterials::AutoTaggingTest < ActiveSupport::TestCase
  TOKEN = "a" * 64

  setup do
    @user = users(:one)
    @organization = organizations(:one)
    policy = configure_ai!(@organization, { "enabled" => true, "gemini" => true, "transcription" => "browser" })
    policy.update!(proper_noun_correction: true, auto_tagging: true)
    @folder = @organization.drive_items.create!(name: "分割済み", owner_user: @user, item_type: :directory)
    @source = create_file("録音", extension: "wav", parent: nil)
    @job = AiAudioJob.create!(organization: @organization, organization_membership: @user.active_membership_for(@organization), source: @source,
      output_folder: @folder, submission_id: SecureRandom.uuid, state: "completed", processing_options: { "gemini" => true, "transcription" => "browser",
        "collection_pipeline" => "two_stage", "proper_noun_correction" => true, "auto_tagging" => true })
    @segments = %w[京阪の放送です。 会議です。].each_with_index.map { |text, index| create_segment(text, index + 1) }
    @tag = @organization.tags.create!(name: "京阪", origin_name: "京阪本線")
    @foreign = organizations(:two).tags.create!(name: "他組織")
    create_review
  end

  test "入力に組織のタグだけを、改名前の名前と一緒に、よく使われている順で添える" do
    used = @organization.tags.create!(name: "車内放送", origin_name: "車内放送")
    @organization.tags.create!(name: "削除済み", deleted_at: Time.current)
    DriveItemTag.create!(organization: @organization, drive_item: @source, tag: used, source: "manual")
    before = input.fetch(:snapshot)
    assert_equal [ { id: used.id, name: "車内放送", aliases: [] }, { id: @tag.id, name: "京阪", aliases: [ "京阪本線" ] } ], input.fetch(:tags)
    used.update!(name: "放送")
    assert_equal before, input.fetch(:snapshot)
  end

  test "素材ごとに選ばれた既存のタグと新しいタグを付け、ほかの素材と元音声には広げない" do
    apply([ select(0, @tag.id, "京阪"), select(0, nil, "JR京都線"), select(1, nil, "会議") ])
    assert_equal [ %w[JR京都線 京阪], %w[会議], [] ], [ *@segments.map(&:drive_item), @source ].map { |item| names(item) }
    assert_equal({ "tagged_count" => 3, "rejected_tag_count" => 0 }, audit.slice("tagged_count", "rejected_tag_count"))
  end

  test "駅名の補正が不要でタグだけが選ばれた録音にも付け、駅名を補正した録音としては扱わない" do
    selected = [ select(0, nil, "京阪本線"), select(1, @tag.id, "京阪") ]
    connection.execute("UPDATE ai_audio_collection_reviews SET stage_progress = " \
      "#{connection.quote({ text: { complete: true }, stations: { skipped: "no_candidates", tags: selected } }.to_json)}")
    apply(selected)
    # 京阪本線は、改名前の名前が同じ「京阪」に結び付く。
    assert_equal [ %w[京阪], %w[京阪] ], @segments.map { |segment| names(segment.drive_item) }
    assert_equal "skipped", AiMaterials::CollectionReview.status(@job.id).fetch("station_names")
    assert_not AiMaterials::CollectionReview.proper_nouns_decided?(@job.id)
  end

  test "渡していないタグの ID、別の録音の素材、形の違う答えは採用しない" do
    later = -> { @organization.tags.create!(name: "後から作られたタグ") }
    apply([ select(0, @foreign.id, "他組織"), { "item_id" => 0, "tag_id" => @tag.id, "name" => "京阪" }, select(0, nil, nil), select(0, nil, "あ" * 101), "x" ],
      before_apply: ->(selected) { selected << select(0, later.call.id, "後から作られたタグ") })
    assert_empty names(@segments[0].drive_item)
    assert_equal 5, audit.fetch("rejected_tag_count")
  end

  test "1件も選ばれなければ付けず、尋ねていなければ監査にも残さない" do
    apply([])
    assert_equal 0, audit.fetch("tagged_count")
    create_review
    apply(nil)
    assert_not audit.key?("tagged_count")
    assert_equal 0, DriveItemTag.count
  end

  test "ポリシーを途中で無効にすると、タグを渡さず、選ばれていても付けない" do
    saved = input
    @organization.ai_usage_policy.update!(auto_tagging: false)
    @organization.reload
    assert_not input.key?(:tags)
    apply([ select(0, @tag.id, "京阪") ], input: saved)
    assert_equal 0, DriveItemTag.count
  end

  test "自動タグ付与なしで作ったジョブには、後で有効にしてもタグを渡さない" do
    @job.update!(processing_options: @job.processing_options.except("auto_tagging"))
    assert_not input.key?(:tags)
  end

  test "利用者が外したタグは、同じ素材をもう一度処理しても復活しない" do
    apply([ select(0, @tag.id, "京阪") ])
    DriveItemTag.sole.update!(removed_at: Time.current)
    create_review
    apply([ select(0, @tag.id, "京阪") ])
    assert_empty names(@segments[0].drive_item)
  end

  test "タグを付けられなくても、補正と命名の反映は止めない" do
    failing = Object.new
    def failing.call(*) = DriveItemTag.connection.execute("SELECT 1 / 0")
    original = Tags::AssignAutomatically.method(:new)
    Tags::AssignAutomatically.define_singleton_method(:new) { |**| failing }
    apply([ select(0, @tag.id, "京阪") ])
    assert_equal "整理後", @folder.reload.name
    assert_equal true, audit.fetch("tagging_failed")
  ensure
    Tags::AssignAutomatically.define_singleton_method(:new, original)
  end

  test "命名のみの録音では、元ファイルに素材ごとのタグが集まる" do
    @segments.each { |segment| segment.update!(drive_item: @source) }
    AiAudioAnalysis.update_all(source_sha256: @source.file_hash)
    @job.update!(output_folder: nil, processing_options: @job.processing_options.merge("naming_only" => true))
    apply([ select(0, @tag.id, "京阪"), select(1, nil, "会議"), select(1, @tag.id, "京阪") ])
    assert_equal %w[京阪 会議].sort, names(@source)
  end

  private

  def input
    connection.execute("UPDATE ai_audio_collection_reviews SET state = 'running', lease_token = '#{TOKEN}', lease_expires_at = now() + interval '5 minutes'")
    AiMaterials::CollectionReview.new.input(@job.id, TOKEN)
  end

  def apply(selected, input: self.input, before_apply: nil)
    before_apply&.call(selected)
    plan = { folder_title: "整理後", items: @segments.map { |segment| { id: segment.id, title: nil, text: nil } }, **(selected ? { tags: selected } : {}) }
    connection.execute("UPDATE ai_audio_collection_reviews SET state = 'applying', input = #{connection.quote(input.to_json)}, result = #{connection.quote(plan.to_json)}")
    AiMaterials::CollectionReview.new.apply(@job.id, TOKEN)
  end

  def select(index, tag_id, name)
    { "item_id" => @segments[index].id, "tag_id" => tag_id, "name" => name }
  end

  def names(item)
    DriveItemTag.visible.where(drive_item_id: item.id).map { |assignment| assignment.tag.name }.sort
  end

  def audit
    AiAuditEvent.where(audio_job_id: @job.id, event: "completed", operation: "collection_review").order(:id).last.details
  end

  def create_segment(text, position)
    segment = @job.ai_audio_segments.create!(drive_item: create_file("素材#{position}", parent: @folder), position: position,
      start_ms: (position - 1) * 1000, end_ms: position * 1000)
    analysis = segment.create_ai_audio_analysis!(source_sha256: "b" * 64, transcription_state: "succeeded", transcription_method: "browser",
      transcription: text, summary_state: "succeeded", summary: { correction_status: "applied", corrected_transcription: text, summary: text })
    AiMaterials::TranscriptWords.store_material!(analysis)
    segment
  end

  def create_file(name, parent:, extension: "mp3")
    @organization.drive_items.create!(name: name, parent: parent, owner_user: @user, item_type: :file, extension: extension,
      storage_key: "#{SecureRandom.uuid}.#{extension}", file_hash: "b" * 64)
  end

  # Go が管理する表。CI には Go の migration が無いので、ここで使う分だけを作る。
  def create_review
    unless connection.data_source_exists?("ai_audio_collection_reviews")
      connection.execute(<<~SQL)
        CREATE TABLE ai_audio_collection_reviews (audio_job_id bigint PRIMARY KEY, state text NOT NULL DEFAULT 'waiting', lease_token text,
          lease_expires_at timestamptz, input jsonb, result jsonb, error_code text, next_attempt_at timestamptz, stage_progress jsonb);
        CREATE FUNCTION finish_ai_audio_collection_apply(job_id bigint, token text) RETURNS boolean LANGUAGE sql AS $$
          WITH changed AS (UPDATE ai_audio_collection_reviews SET state = 'succeeded', lease_token = NULL, lease_expires_at = NULL
            WHERE audio_job_id = job_id AND state = 'applying' AND lease_token = token RETURNING 1)
          SELECT EXISTS (SELECT 1 FROM changed);
        $$;
      SQL
      connection.schema_cache.clear!
    end
    connection.execute("DELETE FROM ai_audio_collection_reviews")
    connection.execute("INSERT INTO ai_audio_collection_reviews (audio_job_id) VALUES (#{@job.id})")
  end

  def connection = ApplicationRecord.connection
end
