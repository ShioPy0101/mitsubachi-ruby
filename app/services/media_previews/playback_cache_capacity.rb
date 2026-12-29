require "fileutils"
require "open3"

module MediaPreviews
  # 再生専用ファイルの容量を管理する。Original とほぼ同じ大きさなので、thumbnail と違い残し続けられない。
  #
  # 守る条件は 2 つ。cache の合計（書き込み中の 1 件を含む）が上限以下であることと、Original の保存や DB と
  # 共有する disk に空きを残すこと。足りなければ最後の再生が古い順に消し、それでも足りなければ変換しない。
  # 派生 cache なので、消したものは次の再生時に作り直せる。
  #
  # どの public method も PlaybackConversionGate の中で呼ぶ。書き込み中のファイルがほかにないことを前提に数える。
  class PlaybackCacheCapacity
    # 容量が足りないため変換しない。Original の問題ではないので、失敗として記憶しない。
    class Insufficient < StandardError; end

    UNUSED_FOR = 14.days
    # 再生中のファイルを消すと、次の Range request で作り直しを待たせる。新しい変換より優先して残す。
    IN_USE_FOR = 1.hour
    STALE_FAILURE_AFTER = 1.hour

    Entry = Data.define(:path, :lock_path, :bytes, :used_at)

    def initialize(
      max_bytes: Rails.configuration.x.media_playback_cache_max_bytes,
      min_free_bytes: Rails.configuration.x.media_playback_min_free_bytes,
      now: Time.current,
      free_bytes: -> { self.class.free_bytes }
    )
      @max_bytes = max_bytes
      @min_free_bytes = min_free_bytes
      @now = now
      @free_bytes = free_bytes
    end

    # 変換を始める前に、出来上がる分の容量を空ける。
    #
    # @param source_bytes [Integer] Original の大きさ
    # @raise [Insufficient] 使われていない cache を消しても足りない場合
    def make_room_for!(source_bytes)
      required = estimated_bytes(source_bytes)
      delete_orphaned_temporary_files
      entries = playback_files
      shortage = shortage_for(entries, required)
      return if shortage <= 0

      removable = entries.reject { |entry| in_use?(entry) }
      # 全部消しても足りないなら、使える cache を無駄に失うだけなので何も消さない。
      delete_oldest(removable, shortage) if removable.sum(&:bytes) >= shortage
      # 消せなかったものや、配信中で領域がまだ戻らないものがあるため、見込みでなく実際の値で決める。
      return if shortage_for(playback_files, required) <= 0

      raise Insufficient, "required_bytes=#{required} shortage_bytes=#{shortage}"
    end

    # 定期的に、使われていないものと、設定の変更や disk の逼迫で上限を超えた分を消す。
    # @return [Integer] 消したファイルの数
    def clean_up
      delete_orphaned_temporary_files
      delete_stale_failures
      removable = playback_files.reject { |entry| in_use?(entry) }
      unused, recent = removable.partition { |entry| entry.used_at <= @now - UNUSED_FOR }
      deleted = unused.count { |entry| delete(entry) }
      deleted += delete_oldest(recent, shortage_for(playback_files, 0))
      Rails.logger.info(
        "[media_previews.playback_cache_capacity] deleted=#{deleted} " \
        "remaining_bytes=#{playback_files.sum(&:bytes)} max_bytes=#{@max_bytes}"
      )
      deleted
    end

    # Rails の process が実際に書き込める空き容量。Ruby の標準 library には statvfs がないため df で読む。
    # @raise [Insufficient] 空き容量が分からない場合。分からないまま HDD を埋めるより変換しない方を選ぶ。
    def self.free_bytes
      output, status = Open3.capture2("df", "-B1", "--output=avail", CachePath.preview_root.to_s, err: File::NULL)
      raise Insufficient, "free disk space is unknown: df failed" unless status.success?

      Integer(output.lines.last.to_s.strip, 10)
    rescue SystemCallError, ArgumentError => error
      raise Insufficient, "free disk space is unknown: #{error.message}"
    end

    private

    # MP4 の時刻表は frame の数だけ増える。最も小さい frame（低 bitrate）でも収まるよう多めに見積もる。
    def estimated_bytes(source_bytes)
      source_bytes + source_bytes / 3 + 1.megabyte
    end

    # あと何 byte 空ければ、required を書いても両方の条件を守れるか。
    def shortage_for(entries, required)
      [
        entries.sum(&:bytes) + required - @max_bytes,
        @min_free_bytes + required - @free_bytes.call
      ].max
    end

    def in_use?(entry)
      entry.used_at > @now - IN_USE_FOR
    end

    def delete_oldest(entries, shortage)
      deleted = 0
      entries.sort_by(&:used_at).each do |entry|
        break if shortage <= 0
        next unless delete(entry)

        shortage -= entry.bytes
        deleted += 1
      end
      deleted
    end

    def directory_pattern
      CachePath.preview_root.join("organization-*", "drive-item-*", "playback-v*")
    end

    def playback_files
      Dir.glob(directory_pattern.join("*.mp4").to_s).filter_map do |path|
        lock_path = File.join(File.dirname(path), ".#{File.basename(path)}.lock")
        # lock file を失ったものも合計から漏らさない。使った時刻が分からないので、今使ったものとして扱う。
        FileUtils.touch(lock_path) unless File.exist?(lock_path)
        Entry.new(path:, lock_path:, bytes: File.size(path), used_at: File.mtime(lock_path))
      rescue Errno::ENOENT
        # 完全削除と重なって消えたもの。
        nil
      end
    end

    # PlaybackGenerator の再利用と同じ lock を取り、一覧を作った後に再生されたファイルを消さない。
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

    # 変換は同時に 1 件だけなので、gate の中で見える一時 file は、process の強制終了で残ったものしかない。
    def delete_orphaned_temporary_files
      FileUtils.rm_f(Dir.glob(directory_pattern.join(".*.tmp-*.mp4").to_s))
    end

    def delete_stale_failures
      Dir.glob(directory_pattern.join(".*.failed").to_s).each do |path|
        FileUtils.rm_f(path) if File.mtime(path) < @now - STALE_FAILURE_AFTER
      rescue Errno::ENOENT
        nil
      end
    end
  end
end
