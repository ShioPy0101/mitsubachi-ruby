class AiAudioTranscriptionRequest < ApplicationRecord
  belongs_to :organization
  has_many :ai_audio_transcription_batches, dependent: :nullify

  OUTCOMES = %w[answered unusable].freeze

  validates :outcome, inclusion: { in: OUTCOMES }
end
