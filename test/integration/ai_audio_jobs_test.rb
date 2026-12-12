require "test_helper"

class AiAudioJobsTest < ActionDispatch::IntegrationTest
  setup do
    @actor = users(:one)
    @organization = organizations(:one)
    @path = "/api/v1/organizations/#{@organization.id}/ai_audio_jobs"
    @membership = @actor.active_membership_for(@organization)
    @membership.create_ai_material_membership_setting!(enabled: true, can_split: true)
    @organization.create_ai_material_tenant_setting!(processing_options: { "enabled" => true })
    @saved_paths = []
    sign_in_with_magic_link(@actor)
  end

  teardown do
    @saved_paths.each { |path| FileUtils.rm_f(path) }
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

  test "処理中の同じ音声は再登録できる別の音声とは区別する" do
    first = create_audio!(organization: @organization)
    second = create_audio!(organization: @organization)
    post @path, params: { source_ids: [ first.id ], submission_id: SecureRandom.uuid }, as: :json
    assert_response :accepted
    post @path, params: { source_ids: [ first.id ], submission_id: SecureRandom.uuid }, as: :json
    assert_response :conflict
    post @path, params: { source_ids: [ second.id ], submission_id: SecureRandom.uuid }, as: :json
    assert_response :accepted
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
    @membership.ai_material_membership_setting.update!(can_split: false)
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

  private

  def create_audio!(organization:, content: wav)
    file = organization.drive_items.create!(name: SecureRandom.hex(8), owner_user: @actor, item_type: :file,
                                          extension: "wav", storage_key: "#{SecureRandom.uuid}.wav", content_type: "audio/wav")
    path = file.absolute_storage_path
    FileUtils.mkdir_p(path.dirname)
    path.binwrite(content)
    @saved_paths << path
    file
  end

  def wav
    samples = "\0" * 160
    "RIFF" + [ 36 + samples.bytesize ].pack("V") + "WAVEfmt " +
      [ 16, 1, 1, 8000, 16000, 2, 16 ].pack("VvvVVvv") + "data" + [ samples.bytesize ].pack("V") + samples
  end
end
