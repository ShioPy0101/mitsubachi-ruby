require "test_helper"

class TranscriptSearchApiTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:one)
    @organization = organizations(:one)
    @membership = @user.active_membership_for(@organization)
    configure_ai!(@organization, { "enabled" => true })
    @folder = create_item("素材フォルダー", item_type: :directory)
    @source = create_item("元音声")
    @material = create_item("素材1", parent: @folder)
    @job = AiAudioJob.create!(organization: @organization, organization_membership: @membership, source: @source,
      submission_id: SecureRandom.uuid, state: "completed", source_sha256: "a" * 64, source_duration_ms: 90_000)
    segment = @job.ai_audio_segments.create!(drive_item: @material, position: 1, start_ms: 60_000, end_ms: 90_000)
    analysis = segment.create_ai_audio_analysis!(source_sha256: "a" * 64, transcription_state: "succeeded", transcription: "次は渋谷です。",
      transcription_segments: [ { "start" => 5, "end" => 7, "text" => "次は渋谷です。" } ])
    AiMaterials::TranscriptWords.store_material!(analysis)
    AiMaterials::TranscriptSentences.rebuild!(@job)
    @path = "/api/v1/organizations/#{@organization.id}/drive_items"
    sign_in_with_magic_link(@user)
  end

  test "組織全体の検索はファイルごとに所属フォルダーと再生位置を返す" do
    get "#{@path}/transcript_search", params: { q: "渋谷", scope: "organization" }

    assert_response :ok
    assert_equal "private, no-store", response.headers["Cache-Control"]
    results = response.parsed_body.fetch("data").index_by { |result| result.dig("file", "id") }
    assert_equal [ @source.id, @material.id ].sort, results.keys.sort
    material = results.fetch(@material.id)
    assert_equal [ "素材1", @folder.id, "素材フォルダー" ], material.fetch("file").values_at("name", "parent_id", "parent_name")
    assert_equal 1, material.fetch("match_count")
    assert_equal [ { "start_ms" => 5_000, "end_ms" => 7_000, "text" => "次は渋谷です。", "precise" => true } ], material.fetch("matches")
    assert_equal 65_000, results.fetch(@source.id).dig("matches", 0, "start_ms")
    assert_equal({ "current_page" => 1, "per_page" => 20, "total_pages" => 1, "total_count" => 2 }, response.parsed_body.fetch("meta"))
  end

  test "現在のフォルダーの検索は直下のファイルだけを返す" do
    get "#{@path}/transcript_search", params: { q: "渋谷" }
    assert_equal [ @source.id ], result_ids
    get "#{@path}/transcript_search", params: { q: "渋谷", scope: "current", parent_id: @folder.id }
    assert_equal [ @material.id ], result_ids
  end

  test "ページの大きさを守り、続きのページと全件数を返す" do
    get "#{@path}/transcript_search", params: { q: "渋谷", scope: "organization", per_page: 1, page: 2 }
    assert_equal 1, result_ids.size
    assert_equal({ "current_page" => 2, "per_page" => 1, "total_pages" => 2, "total_count" => 2 }, response.parsed_body.fetch("meta"))
    get "#{@path}/transcript_search", params: { q: "", scope: "organization" }
    assert_response :ok
    assert_empty result_ids
  end

  test "1つのファイルの一致箇所を続きまで読める" do
    get "#{@path}/#{@material.id}/transcript_matches", params: { q: "渋谷" }
    assert_response :ok
    assert_equal [ 5_000 ], response.parsed_body.fetch("data").pluck("start_ms")
    assert_equal({ "current_page" => 1, "per_page" => 20, "total_pages" => 1, "total_count" => 1 }, response.parsed_body.fetch("meta"))
    get "#{@path}/#{@material.id}/transcript_matches", params: { q: "渋谷", page: 2 }
    assert_empty response.parsed_body.fetch("data")
  end

  test "元音声で直した本文が、素材のプレビューと検索の両方に反映される" do
    sentence = @job.ai_audio_transcript_sentences.sole
    post "#{@path}/#{@source.id}/audio_transcripts/#{@job.id}/sentences/#{sentence.id}/revisions",
      params: { text: "次は恵比寿です。", base_revision: 0 }, as: :json
    assert_response :created

    get "#{@path}/#{@material.id}/ai_analysis"
    assert_equal [ { "start_ms" => 5_000, "end_ms" => 7_000, "text" => "次は恵比寿です。", "revision" => 1, "precise" => true } ],
      response.parsed_body.dig("data", "sentences")
    get "#{@path}/transcript_search", params: { q: "恵比寿", scope: "organization" }
    assert_equal [ @source.id, @material.id ].sort, result_ids.sort
    get "#{@path}/transcript_search", params: { q: "渋谷", scope: "organization" }
    assert_empty result_ids
  end

  test "AI機能が無効な組織では検索できない" do
    configure_ai!(@organization, { "enabled" => false })
    [ "transcript_search", "#{@material.id}/transcript_matches" ].each do |path|
      get "#{@path}/#{path}", params: { q: "渋谷" }
      assert_response :forbidden, path
      assert_nil response.parsed_body["data"], path
    end
  end

  test "所属していない組織の文字起こしは、システム管理者にだけ返す" do
    other = users(:two)
    delete "/api/v1/logout"
    sign_in_with_magic_link(other)
    get "#{@path}/transcript_search", params: { q: "渋谷", scope: "organization" }
    assert_response :not_found

    other.update!(role: :system_admin)
    get "#{@path}/transcript_search", params: { q: "渋谷", scope: "organization" }
    assert_response :ok
    assert_equal [ @source.id, @material.id ].sort, result_ids.sort
    get "#{@path}/#{@material.id}/transcript_matches", params: { q: "渋谷" }
    assert_response :ok
    assert_equal [ 5_000 ], response.parsed_body.fetch("data").pluck("start_ms")

    # 検索の範囲は、所属している組織を含めて URL の組織だけ。
    configure_ai!(organizations(:two), { "enabled" => true })
    get "/api/v1/organizations/#{organizations(:two).id}/drive_items/transcript_search", params: { q: "渋谷", scope: "organization" }
    assert_response :ok
    assert_empty result_ids
  end

  test "ログインしていなければ検索できない" do
    delete "/api/v1/logout"
    get "#{@path}/transcript_search", params: { q: "渋谷" }
    assert_response :unauthorized
  end

  test "ゴミ箱のファイルと別の組織のファイルの一致箇所は返さない" do
    @material.update!(deleted_at: Time.current)
    get "#{@path}/#{@material.id}/transcript_matches", params: { q: "渋谷" }
    assert_response :not_found
    get "#{@path}/transcript_search", params: { q: "渋谷", scope: "organization" }
    assert_equal [ @source.id ], result_ids

    foreign = create_item("別の組織の音声", organization: organizations(:two))
    get "#{@path}/#{foreign.id}/transcript_matches", params: { q: "渋谷" }
    assert_response :not_found
  end

  private

  def result_ids
    response.parsed_body.fetch("data").map { |result| result.dig("file", "id") }
  end

  def create_item(name, item_type: :file, organization: @organization, parent: nil)
    file = item_type == :file ? { extension: "mp3", storage_key: "#{SecureRandom.uuid}.mp3", content_type: "audio/mpeg" } : {}
    organization.drive_items.create!(name: name, item_type: item_type, owner_user: @user, parent: parent, **file)
  end
end
