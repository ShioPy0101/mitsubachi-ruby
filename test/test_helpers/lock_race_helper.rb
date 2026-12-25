# ロックの取り合いを、実行のたびに同じ順で起こす。別々の DB 接続を使うので、テストのトランザクションは無効にすること。
module LockRaceHelper
  LOCK_WAIT_SECONDS = 10

  # hold で行をロックしたまま tasks を1つずつ別の接続で始め、どれもロック待ちになったのを確かめてから放す。
  # 待ち行列に並ぶ順は tasks の順になる。各 task の戻り値（例外ならその例外）を返す。
  def race_behind(hold, *tasks)
    threads = []
    ApplicationRecord.transaction do
      hold.call
      tasks.each do |task|
        pids = Queue.new
        threads << on_other_connection { pids << backend_pid; task.call }
        wait_until_blocked(pids.pop)
      end
    end
    threads.map(&:value)
  ensure
    threads&.each(&:join)
  end

  # 別の接続で処理し、例外は値として返す（スレッドの中で消えないように）。
  def on_other_connection
    Thread.new do
      ActiveRecord::Base.connection_pool.with_connection { yield }
    rescue StandardError => error
      error
    end
  end

  private

  def backend_pid
    ApplicationRecord.connection.select_value("SELECT pg_backend_pid()").to_i
  end

  def wait_until_blocked(pid)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + LOCK_WAIT_SECONDS
    until ApplicationRecord.uncached { ApplicationRecord.connection.select_value("SELECT EXISTS (SELECT 1 FROM pg_locks WHERE pid = #{Integer(pid)} AND NOT granted)") }
      raise "ロックを待たずに進んだ処理があります" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

      sleep 0.01
    end
  end
end
