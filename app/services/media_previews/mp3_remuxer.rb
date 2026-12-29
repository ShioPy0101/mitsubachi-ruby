require "open3"

module MediaPreviews
  # MP3 の音声データを再エンコードせず、正確な時刻表を持つ MP4 コンテナへ格納し直す。
  #
  # MP3 には frame ごとの位置の表がなく、Chromium（FFmpeg の AVFMT_FLAG_FAST_SEEK）は VBR の位置を推定で決めるため、
  # シーク後の音声が数秒ずれる。誤差は時刻ごとに違い補正できないので、表を持つ container に移して推定をなくす。
  class Mp3Remuxer
    # 読み書きの量だけで決まる処理。HDD 上の数時間の録音でも収まり、Puma の thread を長く占有しない値にする。
    DEFAULT_TIMEOUT = 60
    OUTPUT_LIMIT = 4_000

    class GenerationError < StandardError; end
    class ToolUnavailable < GenerationError; end

    def initialize(ffmpeg_path: ENV.fetch("MEDIA_FFMPEG_PATH", "ffmpeg"), timeout: DEFAULT_TIMEOUT)
      @ffmpeg_path = ffmpeg_path
      @timeout = timeout
    end

    # @raise [ToolUnavailable] FFmpeg を起動できない場合
    # @raise [GenerationError] 変換の失敗・時間切れ
    def call(input_path:, output_path:)
      success, output = run(command(input_path, output_path))
      raise GenerationError, "FFmpeg failed: #{output}" unless success

      output_path
    end

    private

    def command(input_path, output_path)
      [
        @ffmpeg_path, "-nostdin", "-hide_banner", "-loglevel", "error",
        # 入力形式を固定し、MP3 と申告された playlist などが他の file や URL を読むのを防ぐ。
        "-protocol_whitelist", "file", "-f", "mp3", "-i", input_path.to_s,
        # カバー画像は映像 track になり、タグは再生に使わない。音声だけを移す。
        "-map", "0:a:0", "-map_metadata", "-1", "-c:a", "copy",
        # 16 kHz 未満の MP3 は MP4 の規格外として拒否されるが、Chromium は正しく再生できる。
        "-strict", "unofficial",
        "-movflags", "+faststart", "-f", "mp4", "-y", output_path.to_s
      ]
    end

    def run(argv)
      Open3.popen2e(*argv) do |stdin, output, process|
        stdin.close
        reader = Thread.new { drain(output) }
        unless process.join(@timeout)
          Process.kill("KILL", process.pid)
          process.join
          raise GenerationError, "FFmpeg timed out after #{@timeout} seconds"
        end
        [ process.value.success?, reader.value ]
      end
    rescue Errno::ENOENT, Errno::EACCES
      raise ToolUnavailable, "FFmpeg is not available: #{@ffmpeg_path}"
    end

    # 壊れた MP3 は大量の警告を出す。pipe を詰まらせずに読み切り、先頭だけを残す。
    def drain(output)
      kept = +""
      while (chunk = output.read(4_096))
        kept << chunk if kept.bytesize < OUTPUT_LIMIT
      end
      kept.byteslice(0, OUTPUT_LIMIT).scrub
    rescue IOError
      kept
    end
  end
end
