class AiAudioExportRequest < ApplicationRecord
  belongs_to :ai_audio_job
  belongs_to :user
end
