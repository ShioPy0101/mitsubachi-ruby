require "test_helper"
require "open3"
require "tmpdir"

class MediaPreviewsMp3RemuxerTest < ActiveSupport::TestCase
  test "VBR・CBR・低サンプルレートの音声データを変えずにMP4へ格納する" do
    skip "FFmpeg is not installed" unless system("ffmpeg", "-version", out: File::NULL, err: File::NULL)

    Dir.mktmpdir do |directory|
      {
        "vbr" => %w[-ar 44100 -q:a 4],
        "cbr" => %w[-ar 44100 -b:a 128k],
        # MP4 の規格外として既定では拒否される。
        "low-rate" => %w[-ar 8000 -q:a 5]
      }.each do |name, options|
        input = File.join(directory, "#{name}.mp3")
        output = File.join(directory, "#{name}.mp4")
        ffmpeg("-f", "lavfi", "-i", "anoisesrc=d=5:s=1,tremolo=f=0.5:d=1", "-metadata", "title=秘密", *options, input)
        original = File.binread(input)

        MediaPreviews::Mp3Remuxer.new.call(input_path: input, output_path: output)

        assert_equal audio_packets(input), audio_packets(output), "#{name} の音声データが変わった"
        assert_equal original, File.binread(input)
        # 再生開始前に末尾まで読ませないよう、時刻表を音声データより前に置く。
        payload = File.binread(output)
        assert_operator payload.index("moov"), :<, payload.index("mdat")
        refute_includes payload, "秘密".b
      end
    end
  end

  test "MP3ではない内容は失敗にする" do
    skip "FFmpeg is not installed" unless system("ffmpeg", "-version", out: File::NULL, err: File::NULL)

    Dir.mktmpdir do |directory|
      input = File.join(directory, "playlist.mp3")
      File.write(input, "#EXTM3U\n#EXTINF:1,\n/etc/passwd\n")

      assert_raises(MediaPreviews::Mp3Remuxer::GenerationError) do
        MediaPreviews::Mp3Remuxer.new.call(input_path: input, output_path: File.join(directory, "out.mp4"))
      end
    end
  end

  test "FFmpegが存在しない場合はToolUnavailableを返す" do
    assert_raises(MediaPreviews::Mp3Remuxer::ToolUnavailable) do
      MediaPreviews::Mp3Remuxer.new(ffmpeg_path: "/definitely-missing/ffmpeg")
        .call(input_path: "/tmp/input.mp3", output_path: "/tmp/output.mp4")
    end
  end

  test "時間切れでは変換を止めて失敗にする" do
    Dir.mktmpdir do |directory|
      command = File.join(directory, "slow-ffmpeg")
      File.write(command, "#!/bin/sh\nexec sleep 30\n")
      File.chmod(0o755, command)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      error = assert_raises(MediaPreviews::Mp3Remuxer::GenerationError) do
        MediaPreviews::Mp3Remuxer.new(ffmpeg_path: command, timeout: 0.2)
          .call(input_path: "/tmp/input.mp3", output_path: "/tmp/output.mp4")
      end

      assert_includes error.message, "timed out"
      assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
    end
  end

  private

  def ffmpeg(*arguments)
    output, status = Open3.capture2e("ffmpeg", "-v", "error", "-y", *arguments)
    assert status.success?, output
  end

  # container を除いた、圧縮されたままの音声データの hash。
  def audio_packets(path)
    output, status = Open3.capture2("ffmpeg", "-v", "error", "-i", path, "-map", "0:a:0", "-c", "copy", "-f", "data", "-")
    assert status.success?
    Digest::SHA256.hexdigest(output)
  end
end
