class AiAudioSegment < ApplicationRecord
  belongs_to :ai_audio_job
  belongs_to :drive_item
  has_one :ai_audio_analysis, dependent: :restrict_with_error
end
