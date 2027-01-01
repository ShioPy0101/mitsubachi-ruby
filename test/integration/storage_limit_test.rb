require "test_helper"

class StorageLimitTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:one)
    @organization = organizations(:one)
    # 固定データの使用量に左右されないよう、上限は今の使用量からの差で決める。AI は使えない組織のまま確かめる。
    @policy = AiUsagePolicy.create!(name: "storage", ai_enabled: false, transcription_method: "none", cloud_correction: false)
    @organization.update!(ai_usage_policy: @policy)
    @path = "/api/v1/organizations/#{@organization.id}/drive_items"
    @tempfiles = []
    sign_in_with_magic_link(@user)
  end

  teardown do
    @tempfiles.each(&:close!)
    DriveItem.where(name: %w[a b c]).filter_map { |item| item.absolute_storage_path if item.storage_key }.each { |path| FileUtils.rm_f(path) }
  end

  test "上限までは保存し、超える保存だけを拒んで、ゴミ箱も使用量に数える" do
    allow_bytes!(10)
    upload("a", 6)
    assert_response :created
    first = DriveItem.find(response.parsed_body.fetch("id"))
    assert_no_difference -> { DriveItem.count } do
      upload("b", 5)
      assert_response :unprocessable_content
    end
    error = response.parsed_body.fetch("error")
    assert_equal "storage_limit_exceeded", error.fetch("code")
    assert_equal [ quota.usage[:storage_limit_bytes], quota.used_bytes, 5 ], error.fetch("details").values_at("limit_bytes", "used_bytes", "requested_bytes")

    # 削除しただけでは空かない。完全に削除すると空く。
    delete "#{@path}/#{first.id}"
    assert_response :ok
    upload("b", 5)
    assert_response :unprocessable_content
    post "#{@path}/#{first.id}/restore"
    assert_response :ok
    delete "#{@path}/#{first.id}"
    delete "#{@path}/#{first.id}/purge"
    assert_response :ok
    upload("b", 10)
    assert_response :created
  end

  test "ゴミ箱への移動と復元は内訳だけを変え、完全削除は合計を減らす" do
    get "/api/v1/organizations/#{@organization.id}/storage_usage"
    assert_response :ok
    before = response.parsed_body.fetch("data")
    assert_nil before.fetch("storage_limit_bytes")
    upload("a", 6)
    id = response.parsed_body.fetch("id")
    growth = lambda do
      get "/api/v1/organizations/#{@organization.id}/storage_usage"
      %w[storage_used_bytes storage_trash_bytes].map { |key| response.parsed_body.dig("data", key) - before.fetch(key) }
    end
    assert_equal [ 6, 0 ], growth.call
    delete "#{@path}/#{id}"
    assert_equal [ 6, 6 ], growth.call
    post "#{@path}/#{id}/restore"
    assert_equal [ 6, 0 ], growth.call
    delete "#{@path}/#{id}"
    delete "#{@path}/#{id}/purge"
    assert_equal [ 0, 0 ], growth.call
    get "/api/v1/organizations/#{organizations(:two).id}/storage_usage"
    assert_response :not_found
  end

  test "無制限と保存不可を区別し、上限を下げても既存のファイルは操作できる" do
    upload("a", 6)
    assert_response :created
    item = DriveItem.find(response.parsed_body.fetch("id"))
    @policy.update!(storage_limit_bytes: 0)
    upload("b", 1)
    assert_response :unprocessable_content
    post @path, params: { name: "c", item_type: "directory" }, as: :json
    assert_response :created
    patch "#{@path}/#{item.id}/move", params: { parent_id: response.parsed_body.fetch("id") }, as: :json
    assert_response :ok
    assert item.reload.deleted_at.nil?
  end

  test "ほかの組織への移動は移動先の上限で判定する" do
    other = organizations(:two)
    @user.organization_memberships.create!(organization: other, role: :member, status: :active)
    limited = AiUsagePolicy.create!(name: "limited", ai_enabled: false, transcription_method: "none", cloud_correction: false)
    other.update!(ai_usage_policy: limited)
    upload("a", 6)
    item = DriveItem.find(response.parsed_body.fetch("id"))
    # 最上位どうしの移動は、組織が違っても「同じ場所」として拒まれる。
    item.update!(parent: @organization.drive_items.create!(name: "c", owner_user: @user, item_type: :directory))
    limited.update!(storage_limit_bytes: DriveItems::StorageQuota.new(other).used_bytes + 5)

    move = -> { post "#{@path}/bulk_move", params: { drive_item_ids: [ item.id ], ids: [ item.id ], destination_organization_id: other.id }, as: :json }
    move.call
    assert_response :unprocessable_content
    assert_equal "storage_limit_exceeded", response.parsed_body.dig("error", "code")
    assert_equal @organization, item.reload.organization
    patch "#{@path}/#{item.id}/move", params: { destination_organization_id: other.id }, as: :json
    assert_response :unprocessable_content
    assert_equal "storage_limit_exceeded", response.parsed_body.dig("error", "code")
    assert_equal @organization, item.reload.organization
    limited.update!(storage_limit_bytes: DriveItems::StorageQuota.new(other).used_bytes + 6)
    move.call
    assert_response :ok
    assert_equal other, item.reload.organization
  end

  test "同じポリシーの組織にも、それぞれの上限を適用する" do
    @policy.update!(storage_limit_bytes: 100)
    organizations = Array.new(2) { |index| Organization.create!(name: "tenant-#{index}", ai_usage_policy: @policy) }
    organizations.first.drive_items.create!(name: "a", owner_user: @user, item_type: :file, extension: "txt", storage_key: "#{SecureRandom.uuid}.txt", file_size: 100)
    assert_raises(DriveItems::StorageQuota::Exceeded) { DriveItems::StorageQuota.new(organizations.first).check!(1) }
    assert_nothing_raised { DriveItems::StorageQuota.new(organizations.second).check!(100) }
  end

  test "AI素材整理の生成が上限を超えると、素材を残さず理由を付けて終える" do
    configure_ai!(@organization, { "enabled" => true })
    source = @organization.drive_items.create!(name: "a", owner_user: @user, item_type: :file, extension: "wav",
      storage_key: "#{SecureRandom.uuid}.wav", content_type: "audio/wav", file_hash: "a" * 64)
    path = source.absolute_storage_path
    FileUtils.mkdir_p(path.dirname)
    path.binwrite("RIFF" + [ 36 ].pack("V") + "WAVEfmt " + [ 16, 1, 1, 8000, 16000, 2, 16 ].pack("VvvVVvv") + "data" + [ 0 ].pack("V"))
    jobs = "/api/v1/organizations/#{@organization.id}/ai_audio_jobs"
    policy = @organization.reload.ai_usage_policy
    policy.update!(storage_limit_bytes: 0)
    post jobs, params: { source_ids: [ source.id ], submission_id: SecureRandom.uuid }, as: :json
    assert_response :unprocessable_content
    assert_equal "storage_limit_exceeded", response.parsed_body.dig("error", "code")

    policy.update!(storage_limit_bytes: quota.used_bytes + 5)
    post jobs, params: { source_ids: [ source.id ], submission_id: SecureRandom.uuid }, as: :json
    assert_response :accepted
    worker = AiMaterials::WorkerJobs.new
    lease = worker.claim
    Tempfile.open([ "segment", ".mp3" ], binmode: true) do |mp3|
      mp3.write("ID3\x03\x00\x00\x00\x00\x00\x00".b)
      mp3.rewind
      assert_no_difference -> { DriveItem.count } do
        assert_raises(DriveItems::StorageQuota::Exceeded) do
          worker.complete(job_id: lease[:id], token: lease[:lease_token], intervals: [ [ 0, 1000 ] ], files: [ { tempfile: mp3 } ])
        end
      end
    end
    job = AiAudioJob.find(lease[:id])
    assert_equal [ "failed", "storage_limit_exceeded", 0 ], [ job.state, job.error_code, job.ai_audio_segments.count ]
    assert_equal "storage_limit_exceeded", AiAuditEvent.where(audio_job_id: job.id, event: "failed").sole.details.fetch("reason")
  end

  test "管理画面の API で上限を設定し、使用量と一緒に確認する" do
    admin = users(:two)
    admin.update!(role: :system_admin)
    sign_in_with_magic_link(admin)
    path = "/api/v1/system_admin/ai_usage_policies/#{@policy.id}"
    [ 15_000_000_000, 0, nil ].each do |limit|
      patch path, params: { storage_limit_bytes: limit, lock_version: @policy.reload.lock_version }, as: :json
      assert_response :ok
      limit.nil? ? assert_nil(response.parsed_body.dig("data", "storage_limit_bytes")) : assert_equal(limit, response.parsed_body.dig("data", "storage_limit_bytes"))
      get "/api/v1/admin/organizations/#{@organization.id}"
      assert_equal [ quota.used_bytes, limit ], response.parsed_body.fetch("data").values_at("storage_bytes", "storage_limit_bytes")
    end
    [ -1, 1.5, "15", AiUsagePolicy::MAXIMUM_STORAGE_LIMIT_BYTES + 1 ].each do |limit|
      patch path, params: { storage_limit_bytes: limit, lock_version: @policy.reload.lock_version }, as: :json
      assert_response :unprocessable_content, limit.inspect
    end
  end

  private

  def quota
    DriveItems::StorageQuota.new(@organization.reload)
  end

  def allow_bytes!(bytes)
    @policy.update!(storage_limit_bytes: quota.used_bytes + bytes)
  end

  def upload(name, bytes)
    file = Tempfile.new([ name, ".txt" ])
    @tempfiles << file
    file.write(name * bytes)
    file.flush
    post @path, params: { name: name, item_type: "file", file: Rack::Test::UploadedFile.new(file.path, "text/plain") }
  end
end
