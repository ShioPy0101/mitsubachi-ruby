class AiAudioJob < ApplicationRecord
  enum :state, { queued: "queued", running: "running", completed: "completed", failed: "failed" }, prefix: true

  belongs_to :organization
  belongs_to :organization_membership
  belongs_to :source, class_name: "DriveItem"
  belongs_to :destination, class_name: "DriveItem", optional: true
  belongs_to :output_folder, class_name: "DriveItem", optional: true
  has_many :ai_audio_segments, dependent: :destroy

  def status_json
    {
      id: id, source_id: source_id, source_name: source.name, destination_id: destination_id,
      output_folder_id: output_folder_id, state: state, error_code: error_code,
      processing_options: processing_options&.slice("transcription", "gemini"),
      **(processing_options ? analysis_progress : {})
    }
  end
  private

  def analysis_progress
    segments = ai_audio_segments.to_a
    analyses = segments.filter_map(&:ai_audio_analysis)
    summary = processing_options["gemini"]
    finished = analyses.count do |row|
      row.transcription_state == "succeeded" && (!summary || row.summary_state == "succeeded" || row.transcription.blank?)
    end
    failed = analyses.count do |row|
      row.transcription_state == "failed" || row.summary_state == "failed" || row.summary&.fetch("correction_status", nil) == "not_applied" ||
        (summary && row.transcription_state == "succeeded" && row.transcription.present? && row.summary_state == "idle" && !row.correction_requested)
    end
    {
      generated_count: segments.size, analyzed_count: finished, failed_count: failed,
      analysis_running: analyses.any?(&:active?)
    }
  end
end
