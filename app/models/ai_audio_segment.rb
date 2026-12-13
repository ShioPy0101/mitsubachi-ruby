class AiAudioSegment < ApplicationRecord
  def self.provisional_name(position)
    format("segment_%03d", position)
  end

  belongs_to :ai_audio_job
  belongs_to :drive_item
end
