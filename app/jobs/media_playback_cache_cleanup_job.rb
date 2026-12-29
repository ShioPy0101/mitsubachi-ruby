# MP3 の再生専用ファイルのうち、使われていないものと上限を超えた分を消す（MediaPreviews::PlaybackCacheCleanup）。
class MediaPlaybackCacheCleanupJob < ApplicationJob
  queue_as :maintenance

  def perform
    MediaPreviews::PlaybackCacheCleanup.new.call
  end
end
