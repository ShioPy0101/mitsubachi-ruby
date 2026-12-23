class AiAudioTranscriptionBatch < ApplicationRecord
  belongs_to :ai_audio_job
  belongs_to :ai_audio_transcription_request, optional: true
  has_many :ai_audio_transcript_words, dependent: :delete_all

  scope :available, ->(now) {
    where(state: %w[queued quota_waiting], available_at: ..now)
      .or(where(state: "running", lease_expires_at: ..now))
  }
end
