class AiAudioAnalysis < ApplicationRecord
  belongs_to :ai_audio_segment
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

  def result_json
    {
      transcription_state: transcription_state, transcription_method: transcription_method,
      transcription_model: transcription_model, transcription: transcription, language: language,
      summary_state: summary_state, summary: summary, summary_model: summary_model, error_code: error_code
    }
  end
end
