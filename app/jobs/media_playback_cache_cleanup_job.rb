# MP3 の再生専用ファイルのうち、使われていないものと上限を超えた分を消す（MediaPreviews::PlaybackCacheCapacity）。
class MediaPlaybackCacheCleanupJob < ApplicationJob
  queue_as :maintenance

  def perform
    # Mp3Remuxer の timeout より長く待ち、変換と重なっただけで整理を飛ばさない。
    gate = MediaPreviews::PlaybackConversionGate.new(wait: MediaPreviews::Mp3Remuxer::DEFAULT_TIMEOUT + 30)
    gate.exclusively { MediaPreviews::PlaybackCacheCapacity.new.clean_up }
  rescue MediaPreviews::PlaybackConversionGate::Busy, MediaPreviews::PlaybackCacheCapacity::Insufficient => error
    # 上限は変換のたびにも守られるため、次の定期実行に任せてよい。
    Rails.logger.warn("[media_playback_cache_cleanup_job] skipped error=#{error.class}: #{error.message}")
  end
end
