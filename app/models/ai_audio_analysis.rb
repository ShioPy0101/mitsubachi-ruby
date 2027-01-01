class AiAudioAnalysis < ApplicationRecord
  # summary には、もう使わない項目を持つ古い行もある。保存した JSON をそのまま返さず、返す項目をここで決める。
  SUMMARY_FIELDS = %w[summary filename_title formatted_transcription corrected_transcription correction_status railway_data_version].freeze

  belongs_to :ai_audio_segment
  has_many :ai_audio_transcript_words, dependent: :delete_all
  has_many :ai_audio_analysis_usages, dependent: :restrict_with_error

  def active?
    [ transcription_state, summary_state ].any? { |state| %w[queued running].include?(state) }
  end

  def operation
    %w[queued running].include?(transcription_state) ? "transcription" : "summary"
  end

  def state_column(operation)
    operation == "transcription" ? :transcription_state : :summary_state
  end

  def invalid_browser_transcript?
    transcription_method == "browser" && AiMaterials::BrowserTranscriptQuality.invalid?(transcription)
  end

  def correction_complete?
    summary_state == "succeeded" && %w[applied non_transit].include?(summary&.fetch("correction_status", nil))
  end

  def result_json(collection_transcription: nil)
    invalid = invalid_browser_transcript?
    {
      transcription_state: transcription_state, transcription_method: transcription_method,
      transcription_model: transcription_model&.start_with?("gemini") ? nil : transcription_model, transcription: invalid ? nil : transcription, language: language,
      transcription_invalid: invalid, summary_state: summary_state, summary: invalid ? nil : summary&.slice(*SUMMARY_FIELDS),
      corrected_transcription: invalid ? nil : summary&.fetch("corrected_transcription", nil),
      collection_transcription: invalid ? nil : collection_transcription,
      summary_model: summary_model, error_code: error_code, transcribed_at: transcribed_at, summarized_at: summarized_at
    }
  end
end
