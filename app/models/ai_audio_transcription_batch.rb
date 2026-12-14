class AiAudioTranscriptionBatch < ApplicationRecord
  belongs_to :ai_audio_job

  scope :available, ->(now) {
    where(state: %w[queued quota_waiting], available_at: ..now)
      .or(where(state: "running", lease_expires_at: ..now))
  }
end
