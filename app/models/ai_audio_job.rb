class AiAudioJob < ApplicationRecord
  enum :state, { queued: "queued", running: "running", completed: "completed", failed: "failed" }, prefix: true

  belongs_to :organization
  belongs_to :organization_membership
  belongs_to :source, class_name: "DriveItem"
  belongs_to :destination, class_name: "DriveItem", optional: true
  belongs_to :output_folder, class_name: "DriveItem", optional: true
  has_many :ai_audio_segments, dependent: :destroy
  scope :ready_to_split, -> {
    where(state: "queued").where(
      "browser_vad IS NOT NULL OR COALESCE(processing_options->>'detection', '') <> 'browser_vad'"
    )
  }

  def browser_vad_pending?
    processing_options&.fetch("detection", nil) == "browser_vad" && browser_vad.nil?
  end

  def status_json
    {
      id: id, source_id: source_id, source_name: source.name, destination_id: destination_id,
      output_folder_id: output_folder_id, state: state, error_code: error_code, split_stage: state_running? ? split_stage : nil,
      processing_options: processing_options&.slice("detection", "transcription", "gemini"),
      collection_review: AiMaterials::CollectionReview.status(id),
      browser_vad_pending: browser_vad_pending?,
      **(processing_options ? analysis_progress : {})
    }
  end
  def organizing_in_progress?
    return false unless processing_options
    return true if state_queued? || state_running?
    return false unless state_completed?

    progress = analysis_progress
    progress.fetch(:analysis_running) ||
      %w[waiting running applying].include?(AiMaterials::CollectionReview.status(id)&.fetch("state")) ||
      (processing_options["transcription"] == "browser" && progress.fetch(:transcribed_count) < progress.fetch(:generated_count))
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
      transcribed_count: analyses.count { |row| row.transcription_state == "succeeded" },
      naming_count: analyses.count { |row| row.summary_state == "succeeded" },
      analysis_running: analyses.any?(&:active?)
    }
  end
end
