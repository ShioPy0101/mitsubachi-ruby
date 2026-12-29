require "fileutils"

module MediaPreviews
  # 再生専用ファイルの変換を、全 process を通じて 1 件ずつに絞る。
  #
  # 変換は request の中で Puma の thread を使う。待つ request も thread を使うので、同時に関われる request の数
  # （変換中 1 件と待機 1 件）と待つ時間の両方を抑え、ほかの API に使う thread を残す。
  # 1 件に絞るのは、HDD では並べて読み書きしても速くならず、書き込み途中のファイルが 1 つだけなら
  # cache の合計容量を正確に数えられるため。
  #
  # file lock なので、process が強制終了しても kernel が解放し、席が埋まったままにならない。
  class PlaybackConversionGate
    # 混雑のため変換できない。呼び出し側は Original の再生へ切り替える。
    class Busy < StandardError; end

    SEATS = 2
    DEFAULT_WAIT = 5
    POLL_INTERVAL = 0.05

    def initialize(wait: DEFAULT_WAIT)
      @wait = wait
    end

    # request から使う。席がなければ待たずに断る。
    # @raise [Busy] 席がない、または待ち時間を超えた場合
    def enter(&block)
      seat = SEATS.times.lazy.filter_map { |number| try_lock("seat-#{number}") }.first
      raise Busy, "all playback conversion seats are taken" unless seat

      begin
        exclusively(&block)
      ensure
        seat.close
      end
    end

    # 変換と容量整理を互いに排他にする。定期 job は Puma の thread を使わないので、席を取らずにこちらを使う。
    # @raise [Busy] 待ち時間を超えた場合
    def exclusively
      deadline = monotonic_now + @wait
      until (lock = try_lock("convert"))
        raise Busy, "another playback conversion is still running" if monotonic_now >= deadline

        sleep POLL_INTERVAL
      end

      begin
        yield
      ensure
        lock.close
      end
    end

    private

    def try_lock(name)
      FileUtils.mkdir_p(CachePath.preview_root, mode: 0o755)
      file = File.open(CachePath.preview_root.join(".playback-#{name}.lock"), File::RDWR | File::CREAT, 0o640)
      return file if file.flock(File::LOCK_EX | File::LOCK_NB)

      file.close
      nil
    end

    def monotonic_now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
