require "test_helper"
require "fileutils"

class MediaPreviewsPlaybackGeneratorTest < ActiveSupport::TestCase
  class FakeRemuxer
    attr_reader :calls, :max_active
    attr_accessor :error, :before_publish

    def initialize
      @calls = 0
      @active = 0
      @max_active = 0
      @mutex = Mutex.new
    end

    def call(input_path:, output_path:)
      @mutex.synchronize do
        @calls += 1
        @active += 1
        @max_active = [ @max_active, @active ].max
      end
      sleep 0.05
      raise error if error

      File.binwrite(output_path, "mp4:#{File.binread(input_path)}")
      before_publish&.call
    ensure
      @mutex.synchronize { @active -= 1 }
    end
  end

  setup do
    @item = drive_items(:child_file)
    @storage_key = "playback-generator-#{SecureRandom.uuid}.mp3"
    @item.update_columns(
      storage_key: @storage_key,
      blob_path: DriveItem.storage_relative_path_for(@storage_key),
      content_type: "audio/mpeg",
      file_hash: Digest::SHA256.hexdigest(@storage_key),
      file_size: 8
    )
    FileUtils.mkdir_p(@item.absolute_storage_path.dirname)
    File.binwrite(@item.absolute_storage_path, "original")
    @remuxer = FakeRemuxer.new
  end

  teardown do
    FileUtils.rm_f(DriveItem.storage_root.join(DriveItem.storage_relative_path_for(@storage_key)))
    MediaPreviews::CachePath.delete_item_cache(organization_id: @item.organization_id, drive_item_id: @item.id)
  end

  test "初回だけ変換し2回目からはcacheを使う" do
    first = generate
    second = generate

    assert first.success?
    refute first.cache_hit
    assert second.cache_hit
    assert_equal 1, @remuxer.calls
    assert_equal "mp4:original", File.binread(path)
    assert_equal "original", File.binread(@item.absolute_storage_path)
    assert_empty Dir.glob(path.dirname.join(".*.tmp-*").to_s)
  end

  test "同じファイルへの同時requestは1回だけ変換する" do
    results = 2.times.map { Thread.new { generate } }.map(&:value)

    assert results.all?(&:success?)
    assert_equal 1, @remuxer.calls
  end

  test "異なるファイルも同時には1件しか変換せずあふれたrequestは記憶せず断る" do
    items = 4.times.map { |index| @item.dup.tap { |item| item.id = @item.id; item.file_hash = "different-#{index}" } }

    results = items.map { |item| Thread.new { generate(item) } }.map(&:value)

    assert_equal 1, @remuxer.max_active
    refused = items.zip(results).reject { |_item, result| result.success? }
    assert refused.all? { |_item, result| result.status == :service_unavailable }
    # 混雑は Original の問題ではないので、空けばすぐに変換できる。
    refused.each { |item, _result| assert generate(item).success? }
  end

  test "変換の失敗を待っていたrequestは同じ変換を繰り返さない" do
    @remuxer.error = MediaPreviews::Mp3Remuxer::GenerationError.new("broken")
    failure_path = MediaPreviews::PlaybackCachePath.new(drive_item: @item).failure_path
    touch = FileUtils.method(:touch)
    # 記録が遅れても、待っている request がその前に入れないことを確かめる。
    slow_touch = lambda do |target, **options|
      sleep 0.3 if target == failure_path
      touch.call(target, **options)
    end

    results = with_replaced(FileUtils, :touch, slow_touch) do
      2.times.map { Thread.new { generate } }.map(&:value)
    end

    assert_equal [ :unprocessable_content ], results.map(&:status).uniq
    assert_equal 1, @remuxer.calls
  end

  test "再利用の確認中に整理で消されたファイルを配信せず作り直す" do
    generate
    result = nil
    File.open(MediaPreviews::PlaybackCachePath.new(drive_item: @item).lock_path, File::RDWR) do |lock|
      lock.flock(File::LOCK_EX)
      request = Thread.new { generate }
      sleep 0.2
      File.delete(path)
      lock.flock(File::LOCK_UN)
      result = request.value
    end

    assert result.success?
    refute result.cache_hit
    assert File.exist?(path)
  end

  test "整理が一覧を作った後に再利用されたファイルは消されない" do
    generate
    old = 15.days.ago.to_time
    File.utime(old, old, MediaPreviews::PlaybackCachePath.new(drive_item: @item).lock_path)
    # 空き容量を読むのは一覧を作った後なので、その間に再生が始まった状態を作れる。
    free_bytes = lambda do
      assert generate.cache_hit
      0
    end
    capacity = MediaPreviews::PlaybackCacheCapacity.new(max_bytes: 1.gigabyte, min_free_bytes: 0, free_bytes:)

    assert_raises(MediaPreviews::PlaybackCacheCapacity::Insufficient) { capacity.make_room_for!(1) }

    assert File.exist?(path)
  end

  test "容量が足りなければ変換を始めず回復すればすぐに使える" do
    full = MediaPreviews::PlaybackCacheCapacity.new(max_bytes: 1.gigabyte, min_free_bytes: 0, free_bytes: -> { 0 })

    assert_equal :service_unavailable, generate(capacity: full).status
    assert_equal 0, @remuxer.calls
    assert generate.success?
  end

  test "改名やタグの変更では作り直さない" do
    generate
    @item.update_columns(name: "改名後", updated_at: 1.day.from_now)

    assert generate.cache_hit
    assert_equal 1, @remuxer.calls
  end

  test "hashのない古いitemも改名では作り直さない" do
    @item.update_columns(file_hash: nil)
    generate
    @item.update_columns(name: "改名後", updated_at: 1.day.from_now)

    assert generate.cache_hit
  end

  test "内容が変わると作り直し以前のファイルを残さない" do
    generate
    previous = path
    File.binwrite(@item.absolute_storage_path, "replaced")
    @item.update_columns(file_hash: Digest::SHA256.hexdigest("replaced"))

    refute generate.cache_hit
    assert_equal "mp4:replaced", File.binread(path)
    refute File.exist?(previous)
  end

  test "再利用してもNginxのETagになるmtimeを変えない" do
    generate
    before = File.mtime(path)
    generate
    assert_equal before, File.mtime(path)

    FileUtils.rm_f(path)
    generate
    assert_equal before, File.mtime(path)
  end

  test "失敗した変換はしばらく繰り返さず期限後にやり直す" do
    @remuxer.error = MediaPreviews::Mp3Remuxer::GenerationError.new("broken")
    2.times { assert_equal :unprocessable_content, generate.status }
    assert_equal 1, @remuxer.calls
    refute File.exist?(path)

    @remuxer.error = nil
    expired = MediaPreviews::PlaybackGenerator::FAILURE_TTL.ago.to_time - 1
    File.utime(expired, expired, MediaPreviews::PlaybackCachePath.new(drive_item: @item).failure_path)
    assert generate.success?
  end

  test "FFmpegがない間の失敗は記憶せず導入後すぐに使える" do
    @remuxer.error = MediaPreviews::Mp3Remuxer::ToolUnavailable.new("missing")
    assert_equal :service_unavailable, generate.status

    @remuxer.error = nil
    assert generate.success?
  end

  test "変換中に完全削除されたファイルの複製を残さない" do
    @remuxer.before_publish = -> { @item.update_columns(purged_at: Time.current) }

    assert_equal :not_found, generate.status
    refute File.exist?(path)
  end

  test "MP3以外は変換しない" do
    @item.update_columns(content_type: "audio/wav")

    assert_equal :unsupported_media_type, generate.status
    assert_equal 0, @remuxer.calls
  end

  private

  def generate(item = @item, capacity: roomy_capacity)
    MediaPreviews::PlaybackGenerator.new(drive_item: item, remuxer: @remuxer, capacity:).call
  end

  # 実行環境の disk の空き容量に結果が左右されないようにする。
  def roomy_capacity
    MediaPreviews::PlaybackCacheCapacity.new(max_bytes: 1.gigabyte, min_free_bytes: 0, free_bytes: -> { 1.terabyte })
  end

  def with_replaced(target, name, replacement)
    original = target.method(name)
    target.define_singleton_method(name) { |*arguments, **options| replacement.call(*arguments, **options) }
    yield
  ensure
    target.define_singleton_method(name, original)
  end

  def path
    MediaPreviews::PlaybackCachePath.new(drive_item: @item).absolute_path
  end
end
