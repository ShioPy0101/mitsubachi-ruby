require "fileutils"

module MediaPreviews
  # 再生専用ファイルの容量を抑える。Original とほぼ同じ大きさなので、thumbnail と違い残し続けられない。
  #
  # しばらく再生されていないものを消し、それでも合計が上限を超えるときは最後の再生が古い順に消す。
  # 派生 cache なので、消したものは次の再生時に作り直せる。
  class PlaybackCacheCleanup
    UNUSED_FOR = 14.days
    # 再生中のファイルを消すと、次の Range request で作り直しを待たせる。上限を一時的に超えても残す。
    IN_USE_FOR = 1.hour
    # 正常な変換は Mp3Remuxer の timeout までに終わる。これより古い一時 file は、process の強制終了で残ったもの。
    STALE_AFTER = 1.hour

    Entry = Data.define(:path, :lock_path, :bytes, :used_at)

    def initialize(max_bytes: Rails.configuration.x.media_playback_cache_max_bytes, now: Time.current)
      @max_bytes = max_bytes
      @now = now
    end

    def call
      delete_stale_files
      entries = playback_files.sort_by(&:used_at)
      total = entries.sum(&:bytes)
      deleted = 0
      entries.each do |entry|
        break if entry.used_at > @now - IN_USE_FOR
        break if entry.used_at > @now - UNUSED_FOR && total <= @max_bytes
        next unless delete(entry)

        total -= entry.bytes
        deleted += 1
      end
      Rails.logger.info("[media_previews.playback_cache_cleanup] deleted=#{deleted} remaining_bytes=#{total} max_bytes=#{@max_bytes}")
      deleted
    end

    private

    def directory_pattern
      CachePath.preview_root.join("organization-*", "drive-item-*", "playback-v*")
    end

    def playback_files
      Dir.glob(directory_pattern.join("*.mp4").to_s).filter_map do |path|
        lock_path = File.join(File.dirname(path), ".#{File.basename(path)}.lock")
        Entry.new(path:, lock_path:, bytes: File.size(path), used_at: File.mtime(lock_path))
      rescue Errno::ENOENT
        # 完全削除と重なって消えたもの。lock file だけがない場合は次の再生で作られる。
        nil
      end
    end

    # 変換と同じ lock を取り、作っている途中や、一覧の後に再生されたファイルを消さない。
    def delete(entry)
      File.open(entry.lock_path, File::RDWR) do |lock|
        return false unless lock.flock(File::LOCK_EX | File::LOCK_NB)
        return false if lock.mtime != entry.used_at

        FileUtils.rm_f(entry.path)
        true
      end
    rescue Errno::ENOENT
      false
    end

    def delete_stale_files
      Dir.glob([ ".*.tmp-*.mp4", ".*.failed" ].map { |name| directory_pattern.join(name).to_s }).each do |path|
        FileUtils.rm_f(path) if File.mtime(path) < @now - STALE_AFTER
      rescue Errno::ENOENT
        nil
      end
    end
  end
end
