class AiAudioSegment < ApplicationRecord
  def self.provisional_name(position)
    format("segment_%03d", position)
  end

  belongs_to :ai_audio_job
  belongs_to :drive_item
  has_one :ai_audio_analysis, dependent: :restrict_with_error

  # 区間の音声がファイル（drive_item）のどこから始まるか。分割した素材は区間のファイルそのもの、
  # 命名のみの区間は元ファイルの中の範囲。
  def item_start_ms
    ai_audio_job.naming_only? ? start_ms : 0
  end
end
