class AiAudioSegment < ApplicationRecord
  belongs_to :ai_audio_job
  belongs_to :drive_item
end
