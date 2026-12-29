require "test_helper"
require "fileutils"
require "tmpdir"

class MediaPreviewsPlaybackCacheCleanupTest < ActiveSupport::TestCase
  setup do
    @original_root = Rails.configuration.x.media_preview_root
    @root = Pathname.new(Dir.mktmpdir)
    Rails.configuration.x.media_preview_root = @root
  end

  teardown do
    Rails.configuration.x.media_preview_root = @original_root
    FileUtils.remove_entry_secure(@root)
  end

  test "しばらく再生されていないファイルだけを消す" do
    old = playback(1, used: 15.days.ago)
    recent = playback(2, used: 13.days.ago)

    assert_equal 1, cleanup
    refute File.exist?(old)
    assert File.exist?(recent)
  end

  test "上限を超えた分を最後の再生が古い順に消す" do
    oldest = playback(1, used: 3.days.ago)
    middle = playback(2, used: 2.days.ago)
    newest = playback(3, used: 1.day.ago)

    assert_equal 1, cleanup(max_bytes: 200)
    refute File.exist?(oldest)
    assert File.exist?(middle)
    assert File.exist?(newest)
  end

  test "再生中のファイルは上限を超えていても消さない" do
    playing = playback(1, used: 10.minutes.ago)

    assert_equal 0, cleanup(max_bytes: 0)
    assert File.exist?(playing)
  end

  test "変換中のファイルは消さない" do
    path = playback(1, used: 15.days.ago)
    File.open(lock_path(path), File::RDWR) do |lock|
      lock.flock(File::LOCK_EX)

      assert_equal 0, cleanup
    end
    assert File.exist?(path)
  end

  test "強制終了で残った一時ファイルだけを消しthumbnailには触れない" do
    path = playback(1, used: 1.day.ago)
    stale = write(path.dirname.join(".a.tmp-1.mp4"), 2.hours.ago)
    running = write(path.dirname.join(".a.tmp-2.mp4"), 1.minute.ago)
    thumbnail = write(@root.join("organization-1/drive-item-1/v1/320-a.jpg"), 1.year.ago)

    cleanup

    refute File.exist?(stale)
    assert File.exist?(running)
    assert File.exist?(thumbnail)
    assert File.exist?(path)
  end

  private

  def cleanup(max_bytes: 1_000)
    MediaPreviews::PlaybackCacheCleanup.new(max_bytes:).call
  end

  def playback(id, used:)
    path = write(@root.join("organization-1/drive-item-#{id}/playback-v1/a.mp4"), 1.year.ago)
    write(lock_path(path), used)
    path
  end

  def lock_path(path)
    path.dirname.join(".#{path.basename}.lock")
  end

  def write(path, time)
    FileUtils.mkdir_p(path.dirname)
    File.binwrite(path, "x" * 100)
    File.utime(time.to_time, time.to_time, path)
    path
  end
end
