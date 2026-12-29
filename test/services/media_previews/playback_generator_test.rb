require "test_helper"
require "fileutils"

class MediaPreviewsPlaybackGeneratorTest < ActiveSupport::TestCase
  class FakeRemuxer
    attr_reader :calls
    attr_accessor :error, :before_publish

    def initialize
      @calls = 0
      @mutex = Mutex.new
    end

    def call(input_path:, output_path:)
      @mutex.synchronize { @calls += 1 }
      sleep 0.05
      raise error if error

      File.binwrite(output_path, "mp4:#{File.binread(input_path)}")
      before_publish&.call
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
    results = 5.times.map { Thread.new { generate } }.map(&:value)

    assert results.all?(&:success?)
    assert_equal 1, @remuxer.calls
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

  def generate
    MediaPreviews::PlaybackGenerator.new(drive_item: @item, remuxer: @remuxer).call
  end

  def path
    MediaPreviews::PlaybackCachePath.new(drive_item: @item).absolute_path
  end
end
