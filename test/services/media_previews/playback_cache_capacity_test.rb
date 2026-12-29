require "test_helper"
require "fileutils"
require "tmpdir"

class MediaPreviewsPlaybackCacheCapacityTest < ActiveSupport::TestCase
  Capacity = MediaPreviews::PlaybackCacheCapacity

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

  test "再利用の確認中のファイルは消さない" do
    path = playback(1, used: 15.days.ago)
    File.open(lock_path(path), File::RDWR) do |lock|
      lock.flock(File::LOCK_SH)

      assert_equal 0, cleanup
    end
    assert File.exist?(path)
  end

  test "強制終了で残った一時ファイルを消しthumbnailには触れない" do
    path = playback(1, used: 1.day.ago)
    orphan = write(path.dirname.join(".a.tmp-1.mp4"), 1.minute.ago)
    thumbnail = write(@root.join("organization-1/drive-item-1/v1/320-a.jpg"), 1.year.ago)

    cleanup

    refute File.exist?(orphan)
    assert File.exist?(thumbnail)
    assert File.exist?(path)
  end

  test "空き容量が下限を割ると上限内でも古い順に消す" do
    oldest = playback(1, used: 3.days.ago)
    newest = playback(2, used: 1.day.ago)

    assert_equal 1, capacity(min_free_bytes: 1_000, free_bytes: -> { 950 }).clean_up
    refute File.exist?(oldest)
    assert File.exist?(newest)
  end

  test "変換の前に出来上がる分の容量を古い順に空ける" do
    oldest = playback(1, used: 3.days.ago)
    newest = playback(2, used: 1.day.ago)

    # 上限に、残る 1 件と新しい 1 件がちょうど収まる。
    capacity(max_bytes: 100 + required(300)).make_room_for!(300)

    refute File.exist?(oldest)
    assert File.exist?(newest)
  end

  test "再生中のファイルを残すと上限を超える変換は断る" do
    playing = playback(1, used: 10.minutes.ago)

    assert_raises(Capacity::Insufficient) { capacity(max_bytes: 99 + required(300)).make_room_for!(300) }
    assert File.exist?(playing)
  end

  test "全部消しても入らない大きさなら使えるcacheを消さずに断る" do
    path = playback(1, used: 3.days.ago)

    assert_raises(Capacity::Insufficient) { capacity(max_bytes: 1_000).make_room_for!(300) }
    assert File.exist?(path)
  end

  test "変換後に残る空き容量が下限を割るなら断る" do
    enough = 500 + required(300)
    capacity(max_bytes: 1.gigabyte, min_free_bytes: 500, free_bytes: -> { enough }).make_room_for!(300)

    assert_raises(Capacity::Insufficient) do
      capacity(max_bytes: 1.gigabyte, min_free_bytes: 500, free_bytes: -> { enough - 1 }).make_room_for!(300)
    end
  end

  test "消しても空き容量が戻らなければ断る" do
    path = playback(1, used: 3.days.ago)

    # 配信中のファイルは、消しても閉じられるまで領域が戻らない。
    assert_raises(Capacity::Insufficient) do
      capacity(max_bytes: 1.gigabyte, free_bytes: -> { required(300) - 50 }).make_room_for!(300)
    end
    refute File.exist?(path)
  end

  test "lock fileを失ったcacheも合計に数える" do
    FileUtils.rm_f(lock_path(playback(1, used: 1.day.ago)))

    assert_raises(Capacity::Insufficient) { capacity(max_bytes: 99 + required(300)).make_room_for!(300) }
  end

  test "実際のdiskの空き容量を読み分からなければ断る" do
    assert_operator Capacity.free_bytes, :>, 0

    Rails.configuration.x.media_preview_root = @root.join("missing")
    assert_raises(Capacity::Insufficient) { Capacity.free_bytes }
  end

  test "定期jobは変換中に整理せず終わってから消す" do
    path = playback(1, used: 15.days.ago)
    job = nil
    MediaPreviews::PlaybackConversionGate.new.enter do
      job = Thread.new { MediaPlaybackCacheCleanupJob.new.perform }
      sleep 0.2
      assert File.exist?(path)
    end
    job.join

    refute File.exist?(path)
  end

  private

  def cleanup(max_bytes: 1_000)
    capacity(max_bytes:).clean_up
  end

  def capacity(max_bytes: 1_000, min_free_bytes: 0, free_bytes: -> { 1.terabyte })
    Capacity.new(max_bytes:, min_free_bytes:, free_bytes:)
  end

  # 実装が見積もる、Original から出来上がるファイルの大きさ。
  def required(source_bytes)
    source_bytes + source_bytes / 3 + 1.megabyte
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
