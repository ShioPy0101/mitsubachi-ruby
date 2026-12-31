require "test_helper"

class AiMaterials::NamingExamplesTest < ActiveSupport::TestCase
  TOKEN = "a" * 64
  EXAMPLES = [ "駅名_放送種別", "東京駅_発車放送" ].freeze

  setup do
    @user = users(:one)
    @organization = organizations(:one)
    configure_ai!(@organization, { "enabled" => true, "gemini" => true, "transcription" => "browser" })
    @folder = @organization.drive_items.create!(name: "分割済み", owner_user: @user, item_type: :directory)
    @source = create_file("録音", extension: "wav", parent: nil)
    @job = AiAudioJob.create!(organization: @organization, organization_membership: @user.active_membership_for(@organization), source: @source,
      output_folder: @folder, submission_id: SecureRandom.uuid, state: "completed",
      processing_options: { "gemini" => true, "transcription" => "browser", "collection_pipeline" => "two_stage" })
    @segment = @job.ai_audio_segments.create!(drive_item: create_file("素材", parent: @folder), position: 1, start_ms: 0, end_ms: 1000)
    analysis = @segment.create_ai_audio_analysis!(source_sha256: "b" * 64, transcription_state: "succeeded", transcription_method: "browser",
      transcription: "次は東京です。", summary_state: "succeeded",
      summary: { correction_status: "applied", corrected_transcription: "次は東京です。", summary: "次は東京です。" })
    AiMaterials::TranscriptWords.store_material!(analysis)
    # Go が管理する表。CI には Go の migration が無いので、ここで使う分だけを作る。
    connection.execute("CREATE TABLE ai_audio_collection_reviews (audio_job_id bigint PRIMARY KEY, state text, lease_token text, " \
      "lease_expires_at timestamptz, input jsonb, result jsonb, stage_progress jsonb, error_code text)")
    connection.schema_cache.clear!
    connection.execute("INSERT INTO ai_audio_collection_reviews (audio_job_id, state, lease_token, lease_expires_at) " \
      "VALUES (#{@job.id}, 'running', '#{TOKEN}', now() + interval '5 minutes')")
  end

  test "空の行と重複を除き、長さと数を制限する" do
    assert_equal EXAMPLES, AiMaterials::NamingExamples.normalize([ " 駅名_放送種別 ", "", "　", "東京駅_発車放送", "駅名_放送種別" ])
    assert_equal [ "駅名 種別" ], AiMaterials::NamingExamples.normalize([ "駅名\n種別" ])
    assert_equal [ "😀" * 50 ], AiMaterials::NamingExamples.normalize([ "😀" * 50 ])
    [ nil, "駅名", [ 1 ], [ nil ], [ { "name" => "駅名" } ], [ "あ" * 51 ], 21.times.map(&:to_s) ].each do |bad|
      assert_raises(AiMaterials::NamingExamples::Invalid, bad.inspect) { AiMaterials::NamingExamples.normalize(bad) }
    end
  end

  test "設定が無ければ、全体補正の入力はこれまでと変わらない" do
    assert_empty input.keys & %i[naming_examples names_recording]
  end

  test "自組織の設定だけを入力に添え、設定を変えても処理中の補正を古いものにしない" do
    before = input.fetch(:snapshot)
    organizations(:two).update!(naming_examples: [ "他組織の形式" ])
    @organization.update!(naming_examples: EXAMPLES)
    assert_equal EXAMPLES, input.fetch(:naming_examples)
    assert_not input.key?(:names_recording)
    assert_equal before, input.fetch(:snapshot)
  end

  test "名前を変えないジョブには渡さず、命名のみのジョブでは録音の名前に使うことを伝える" do
    @organization.update!(naming_examples: EXAMPLES)
    options = @job.processing_options
    @job.update!(processing_options: options.merge("keep_names" => true))
    assert_not input.key?(:naming_examples)

    @segment.update!(drive_item: @source)
    @job.update!(output_folder: nil, processing_options: options.merge("naming_only" => true))
    assert_equal [ EXAMPLES, true ], input.values_at(:naming_examples, :names_recording)
  end

  private

  def input
    AiMaterials::CollectionReview.new.input(@job.id, TOKEN)
  end

  def create_file(name, parent:, extension: "mp3")
    @organization.drive_items.create!(name: name, parent: parent, owner_user: @user, item_type: :file, extension: extension,
      storage_key: "#{SecureRandom.uuid}.#{extension}", file_hash: "b" * 64)
  end

  def connection = ApplicationRecord.connection
end
