require "test_helper"

class DriveAudioSplitRelationsTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:one)
    @organization = organizations(:one)
    @membership = @user.active_membership_for(@organization)
    @source = create_item(@organization, "元音声")
    sign_in_with_magic_link(@user)
  end

  test "Driveの閲覧権限だけで最新の分割結果と移動後の素材を参照できる" do
    old, old_segment = split
    current, segment = split
    folder = @organization.drive_items.create!(name: "移動先", item_type: :directory, owner_user: @user)
    segment.update!(name: "改名済み", parent: folder)
    get endpoint(@organization, @source)
    assert_response :ok
    assert_equal "private, no-store", response.headers["Cache-Control"]
    runs = response.parsed_body.dig("data", "runs")
    assert_equal [ current.id, old.id ], runs.pluck("id")
    assert_equal({ "id" => segment.id, "name" => "改名済み.mp3", "start_ms" => 1_000, "end_ms" => 2_000 },
      runs.first.fetch("segments").sole)
    get endpoint(@organization, segment)
    assert_response :ok
    assert_equal @source.id, response.parsed_body.dig("data", "source", "id")
    assert_equal 1_000, response.parsed_body.dig("data", "source", "start_ms")
    old_segment.update!(deleted_at: Time.current)
    get endpoint(@organization, @source)
    assert_equal [ current.id ], response.parsed_body.dig("data", "runs").pluck("id")
    @source.update!(deleted_at: Time.current)
    get endpoint(@organization, segment)
    assert_nil response.parsed_body.dig("data", "source")
  end

  test "別テナントのファイルは誤って分割に関連付けられても返さない" do
    job, = split
    foreign = create_item(organizations(:two), "別の組織の音声")
    job.ai_audio_segments.create!(drive_item: foreign, position: 2, start_ms: 2_000, end_ms: 3_000)
    get endpoint(@organization, @source)
    assert_equal 1, response.parsed_body.dig("data", "runs", 0, "segments").size
    get endpoint(@organization, foreign)
    assert_response :not_found
  end

  private

  def endpoint(organization, item)
    "/api/v1/organizations/#{organization.id}/drive_items/#{item.id}/audio_split_relations"
  end

  def create_item(organization, name)
    organization.drive_items.create!(name: name, extension: "mp3", item_type: :file, owner_user: @user,
      storage_key: "#{SecureRandom.uuid}.mp3", file_size: 10, content_type: "audio/mpeg")
  end

  def split
    segment = create_item(@organization, SecureRandom.hex(6))
    job = AiAudioJob.create!(organization: @organization, organization_membership: @membership, source: @source,
      submission_id: SecureRandom.uuid, state: "completed")
    job.ai_audio_segments.create!(drive_item: segment, position: 1, start_ms: 1_000, end_ms: 2_000)
    [ job, segment ]
  end
end
