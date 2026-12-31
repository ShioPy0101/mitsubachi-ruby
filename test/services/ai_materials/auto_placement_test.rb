require "test_helper"

# 全体補正の入力から反映までを通して、内容に合う既存のフォルダへの振り分けを確かめる。
class AiMaterials::AutoPlacementTest < ActiveSupport::TestCase
  TOKEN = "a" * 64

  setup do
    @user = users(:one)
    @organization = organizations(:one)
    # 固定データのフォルダを候補に混ぜず、渡した候補の全体を確かめる。
    @organization.drive_items.active.directory.update_all(deleted_at: Time.current)
    configure_ai!(@organization, { "enabled" => true, "gemini" => true, "transcription" => "browser" }).update!(proper_noun_correction: true)
    @inbox = folder("受信")
    @work = folder("仕事")
    @meeting = folder("会議", parent: @work)
    @source = create_file("録音", extension: "wav", parent: @inbox)
    @job = AiAudioJob.create!(organization: @organization, organization_membership: @user.active_membership_for(@organization), source: @source,
      destination: @inbox, submission_id: SecureRandom.uuid, state: "completed", processing_options: { "gemini" => true, "transcription" => "browser",
        "collection_pipeline" => "two_stage", "proper_noun_correction" => true, "keep_names" => true, "folder_mode" => "existing" })
    @segments = %w[会議です。 鳥の声です。].each_with_index.map { |text, index| create_segment(text, index + 1) }
    create_review
  end

  test "入力に、組織の使えるフォルダだけを、最上位からのパスと一緒に、ファイルの多い順で添える" do
    trashed = folder("削除済み", deleted_at: Time.current)
    folder("上の階層がごみ箱にある", parent: trashed)
    organizations(:two).drive_items.create!(name: "他組織", owner_user: users(:two), item_type: :directory)
    before = input.fetch(:snapshot)
    assert_equal({ whole: false, folders: [ { id: @inbox.id, path: [ "受信" ] }, { id: @work.id, path: [ "仕事" ] }, { id: @meeting.id, path: %w[仕事 会議] } ] },
      input.fetch(:placement))
    folder("後から作ったフォルダ")
    assert_equal before, input.fetch(:snapshot)
  end

  test "素材ごとに選ばれた既存のフォルダへ移し、該当なしはドライブ直下に置いて、元音声は動かさない" do
    assert_no_difference -> { DriveItem.directory.count } do
      apply([ choose(0, @meeting.id), choose(1, nil) ])
    end
    assert_equal [ @meeting.id, nil, @inbox.id ], parents
    assert_equal({ "placed_count" => 1, "root_count" => 1, "undecided_count" => 0 }, audit.fetch("placement"))
    assert_equal [ [ "仕事", nil ], [ "会議", @work.id ] ], [ @work, @meeting ].map { |item| item.reload.values_at(:name, :parent_id) }
  end

  test "移した先に同じ名前のファイルがあれば、移す側に番号を付け、元からあるファイルは変えない" do
    existing = create_file("素材1", parent: @meeting)
    before = existing.reload.attributes
    apply([ choose(0, @meeting.id), choose(1, nil) ])
    assert_equal "素材1（1）", @segments[0].drive_item.reload.name
    assert_equal before, existing.reload.attributes
  end

  test "渡していないフォルダ・別の録音の素材・形の違う答えは使わず、選んだ後に捨てられたフォルダには入れない" do
    foreign = organizations(:two).drive_items.create!(name: "他組織", owner_user: users(:two), item_type: :directory)
    saved = input
    later = folder("後から作ったフォルダ")
    apply([ choose(0, foreign.id), choose(0, later.id), { "item_id" => 0, "folder_id" => @meeting.id }, "x", choose(1, @meeting.id) ], input: saved,
      before_apply: -> { @meeting.update!(deleted_at: Time.current) })
    assert_equal [ nil, nil, @inbox.id ], parents
    assert_equal({ "placed_count" => 0, "root_count" => 2, "undecided_count" => 1 }, audit.fetch("placement"))
  end

  test "元ファイルのまま保存する録音は、録音全体の答えで元音声を1つのフォルダへ移す" do
    naming_only!
    assert_equal true, input.dig(:placement, :whole)
    # 素材ごとの答えは、この保存形式では使わない。
    apply([ choose(0, @inbox.id), { "item_id" => nil, "folder_id" => @meeting.id } ])
    assert_equal @meeting.id, @source.reload.parent_id
    assert_equal false, audit.fetch("source_renamed")
  end

  test "元音声は、該当なしと判断されればドライブ直下へ移し、答えが無ければ動かさない" do
    naming_only!
    apply(nil)
    assert_equal @inbox.id, @source.reload.parent_id
    assert_equal 1, audit.dig("placement", "undecided_count")
    create_review
    apply([ { "item_id" => nil, "folder_id" => nil } ])
    assert_nil @source.reload.parent_id
  end

  test "ポリシーを途中で無効にすると、フォルダ名を渡さず、選ばれていても使わない" do
    saved = input
    @organization.ai_usage_policy.update!(proper_noun_correction: false)
    @organization.reload
    @job.reload
    assert_not input.key?(:placement)
    apply([ choose(0, @meeting.id), choose(1, @meeting.id) ], input: saved)
    assert_equal [ nil, nil, @inbox.id ], parents
  end

  test "保存先を選ばないジョブには何も渡さず、ファイルも動かさない" do
    @job.update!(processing_options: @job.processing_options.merge("folder_mode" => "none"))
    assert_not input.key?(:placement)
    apply([ choose(0, @meeting.id) ])
    assert_equal [ @inbox.id ], parents.uniq
    assert_not audit.key?("placement")
  end

  private

  def parents = [ *@segments.map(&:drive_item), @source ].map { |item| item.reload.parent_id }

  def naming_only!
    @segments.each { |segment| segment.update!(drive_item: @source) }
    @job.update!(processing_options: @job.processing_options.merge("naming_only" => true))
  end

  def input
    connection.execute("UPDATE ai_audio_collection_reviews SET state = 'running', lease_token = '#{TOKEN}', lease_expires_at = now() + interval '5 minutes'")
    AiMaterials::CollectionReview.new.input(@job.id, TOKEN)
  end

  def apply(selected, input: self.input, before_apply: nil)
    before_apply&.call
    plan = { folder_title: nil, items: @segments.map { |segment| { id: segment.id, title: nil, text: nil } }, **(selected ? { placements: selected } : {}) }
    connection.execute("UPDATE ai_audio_collection_reviews SET state = 'applying', input = #{connection.quote(input.to_json)}, result = #{connection.quote(plan.to_json)}")
    AiMaterials::CollectionReview.new.apply(@job.id, TOKEN)
  end

  def choose(index, folder_id) = { "item_id" => @segments[index].id, "folder_id" => folder_id }

  def audit
    AiAuditEvent.where(audio_job_id: @job.id, event: "completed", operation: "collection_review").order(:id).last.details
  end

  def folder(name, parent: nil, **attributes)
    @organization.drive_items.create!(name: name, parent: parent, owner_user: @user, item_type: :directory, **attributes)
  end

  def create_segment(text, position)
    segment = @job.ai_audio_segments.create!(drive_item: create_file("素材#{position}", parent: @inbox), position: position,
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

  # Go が管理する表。CI には Go の migration が無いので、ここで使う分だけを作る（AutoTaggingTest と同じ形）。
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
