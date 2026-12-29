require "test_helper"

class MediaPreviewsPlaybackConversionGateTest < ActiveSupport::TestCase
  Gate = MediaPreviews::PlaybackConversionGate

  test "変換中と待機中で席が埋まると残りは待たせず断る" do
    release = Queue.new
    running = hold(release)
    waiting = Thread.new { Gate.new(wait: 10).enter { :waited } }
    # 待機側が 2 つ目の席を取るまで待つ。
    wait_until { waiting.status == "sleep" }

    started = monotonic_now
    assert_raises(Gate::Busy) { Gate.new(wait: 10).enter { flunk "席がないのに入れた" } }
    assert_operator monotonic_now - started, :<, 1

    release << true
    assert_equal :entered, running.value
    assert_equal :waited, waiting.value
  end

  test "待ち時間を超えたら断り席を空ける" do
    release = Queue.new
    running = hold(release)

    2.times { assert_raises(Gate::Busy) { Gate.new(wait: 0.1).enter { flunk "同時に入れた" } } }

    release << true
    running.join
    assert_equal :ok, Gate.new(wait: 0.1).enter { :ok }
  end

  test "処理が例外で終わっても次が入れる" do
    assert_raises(RuntimeError) { Gate.new.enter { raise "failed" } }

    assert_equal :ok, Gate.new(wait: 0.1).enter { :ok }
  end

  test "容量整理は席を使わず変換とだけ排他にする" do
    release = Queue.new
    running = hold(release)
    assert_raises(Gate::Busy) { Gate.new(wait: 0.1).exclusively { flunk "変換中に整理した" } }

    release << true
    running.join
    assert_equal :ok, Gate.new(wait: 0.1).exclusively { :ok }
  end

  test "別processの変換とも排他にする" do
    reader, writer = IO.pipe
    lock_path = MediaPreviews::CachePath.preview_root.join(".playback-convert.lock").to_s
    Gate.new.enter { nil }
    script = 'f = File.open(ARGV[0], "r+"); f.flock(File::LOCK_EX); $stdout.puts "locked"; $stdout.flush; sleep'
    pid = Process.spawn(RbConfig.ruby, "--disable-gems", "-e", script, lock_path, out: writer)
    writer.close
    assert_equal "locked\n", reader.gets
    assert_raises(Gate::Busy) { Gate.new(wait: 0.1).enter { flunk "別 process と同時に入れた" } }

    # 強制終了で lock が残ると、以後すべての変換が止まる。
    Process.kill("KILL", pid)
    Process.wait(pid)
    assert_equal :ok, Gate.new(wait: 1).enter { :ok }
  ensure
    reader&.close
  end

  private

  def hold(release)
    entered = Queue.new
    thread = Thread.new do
      Gate.new.enter do
        entered << true
        release.pop
        :entered
      end
    end
    entered.pop
    thread
  end

  def wait_until
    deadline = monotonic_now + 5
    until yield
      flunk "timed out" if monotonic_now > deadline
      sleep 0.01
    end
  end

  def monotonic_now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
