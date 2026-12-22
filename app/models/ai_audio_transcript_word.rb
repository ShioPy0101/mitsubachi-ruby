class AiAudioTranscriptWord < ApplicationRecord
  belongs_to :ai_audio_job
  belongs_to :ai_audio_transcription_batch, optional: true
  belongs_to :ai_audio_analysis, optional: true
  belongs_to :ai_audio_segment, optional: true
end
