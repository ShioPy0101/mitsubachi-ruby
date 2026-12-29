require "fileutils"
require "securerandom"

module MediaPreviews
  # MP3 の再生専用ファイルを初回だけ作り、以降は cache を返す。
  #
  # 失敗時に Original を代わりに返さない。同じ URL の Range request の途中で中身が MP3 と MP4 で入れ替わると、
  # ブラウザが両方をつないで壊れた音声として読むため、呼び出し側が別の URL（stream）へ切り替える。
  class PlaybackGenerator
    CONTENT_TYPES = %w[audio/mpeg audio/mp3].freeze
    # 壊れたファイルの再変換を抑えつつ、一時的な失敗（容量不足など）からは自動で復帰する。
    FAILURE_TTL = 10.minutes

    Result = Data.define(:success?, :status, :error_message, :cache_hit)

    def initialize(drive_item:, remuxer: Mp3Remuxer.new)
      @drive_item = drive_item
      @cache_path = PlaybackCachePath.new(drive_item:)
      @remuxer = remuxer
    end

    def call
      return failure(:unsupported_media_type, "このファイル形式は変換の対象ではありません") unless mp3?
      return success(cache_hit: true) if cached?
      return conversion_failure if recently_failed?

      FileUtils.mkdir_p(path.dirname, mode: 0o755)
      File.open(@cache_path.lock_path, File::RDWR | File::CREAT, 0o640) do |lock|
        # 同じファイルの同時 request は、先に始めた 1 つの完了を待ってその結果を使う。
        lock.flock(File::LOCK_EX)
        return success(cache_hit: true) if cached?
        return conversion_failure if recently_failed?

        generate!
      end
      return failure(:not_found, "指定されたファイルが見つかりません") if discarded_after_purge?

      success(cache_hit: false)
    rescue Mp3Remuxer::ToolUnavailable => error
      log_failure(error)
      failure(:service_unavailable, "再生専用ファイルの作成機能を利用できません")
    rescue StandardError => error
      log_failure(error)
      remember_failure
      conversion_failure
    end

    private

    def path
      @cache_path.absolute_path
    end

    def mp3?
      CONTENT_TYPES.include?(@drive_item.content_type.to_s.downcase)
    end

    def cached?
      return false unless File.size?(path)

      # 容量整理は最後の再生が古い順に消す。mp4 の mtime は Nginx の ETag になり、再生の途中で変えられないため、
      # 使った時刻は lock file の側に残す。
      FileUtils.touch(@cache_path.lock_path)
      true
    end

    def recently_failed?
      File.mtime(@cache_path.failure_path) > FAILURE_TTL.ago
    rescue Errno::ENOENT
      false
    end

    def generate!
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      source = @drive_item.absolute_storage_path
      temporary_path = path.dirname.join(".#{path.basename('.mp4')}.tmp-#{SecureRandom.hex(8)}.mp4").to_s
      @remuxer.call(input_path: source.to_s, output_path: temporary_path)
      raise "remuxer did not create a playback file" unless File.size?(temporary_path)

      File.chmod(0o644, temporary_path)
      # Nginx の ETag は mtime とサイズから決まる。整理後に作り直しても同じ値になるよう Original に揃える。
      File.utime(Time.current, File.mtime(source), temporary_path)
      File.rename(temporary_path, path)
      FileUtils.touch(@cache_path.lock_path)
      FileUtils.rm_f(@cache_path.failure_path)
      delete_previous_versions
      log("cache_miss duration_ms=#{((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round} " \
          "source_bytes=#{@drive_item.file_size} playback_bytes=#{File.size(path)}")
    ensure
      FileUtils.rm_f(temporary_path) if temporary_path
    end

    # 内容が差し替わった後の古い音声は二度と使わない。
    def delete_previous_versions
      FileUtils.rm_f(Dir.glob(path.dirname.join("*.mp4").to_s) - [ path.to_s ])
    end

    # 変換中に完全削除されると、削除処理の後に音声の複製を公開してしまう。削除は DB への記録、cache の削除の順なので、
    # 公開した後に DB を見れば、必ずどちらかが消す。
    def discarded_after_purge?
      return false if DriveItem.where(organization_id: @drive_item.organization_id).not_purged.exists?(id: @drive_item.id)

      CachePath.delete_item_cache(organization_id: @drive_item.organization_id, drive_item_id: @drive_item.id)
      true
    end

    def remember_failure
      FileUtils.touch(@cache_path.failure_path)
    rescue SystemCallError
      # 印を残せなくても、次の request で変換を試し直すだけでよい。
      nil
    end

    def success(cache_hit:)
      Result.new(true, :ok, nil, cache_hit)
    end

    def failure(status, message)
      Result.new(false, status, message, false)
    end

    def conversion_failure
      failure(:unprocessable_content, "再生専用ファイルを作成できませんでした")
    end

    def log(message, level: :info)
      Rails.logger.public_send(
        level,
        "[media_previews.playback_generator] organization_id=#{@drive_item.organization_id} " \
        "drive_item_id=#{@drive_item.id} #{message}"
      )
    end

    def log_failure(error)
      log("success=false error=#{error.class}: #{error.message.to_s.byteslice(0, 1_000)}", level: :warn)
    end
  end
end
