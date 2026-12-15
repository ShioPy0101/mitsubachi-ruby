class AiAudioJob < ApplicationRecord
  enum :state, { queued: "queued", running: "running", completed: "completed", failed: "failed" }, prefix: true

  belongs_to :organization
  belongs_to :organization_membership
  belongs_to :source, class_name: "DriveItem"
  belongs_to :destination, class_name: "DriveItem", optional: true
  belongs_to :output_folder, class_name: "DriveItem", optional: true
  # Destroy batches before the generated segments and their analysis records.
  has_many :ai_audio_transcription_batches, dependent: :destroy
  has_many :ai_audio_segments, dependent: :destroy

  def batch_transcription?
    cloud_transcription_provider == "gemini_transcribe" && processing_options&.fetch("transcription", nil) == "cloud"
  end
  scope :ready_to_split, -> {
    ready = where(state: "queued").where(
      "browser_vad IS NOT NULL OR COALESCE(processing_options->>'detection', '') <> 'browser_vad'"
    )
    if AiMaterials::BrowserRun.available?
      ready = ready.where(<<~SQL)
        NOT EXISTS (
          SELECT 1 FROM ai_browser_audio_runs AS run WHERE run.audio_job_id = ai_audio_jobs.id
          AND (run.state IN ('interrupted', 'ended') OR (run.state = 'active' AND run.expires_at <= now()))
        )
      SQL
    end
    ready
  }

  def browser_vad_pending?
    processing_options&.fetch("detection", nil) == "browser_vad" && browser_vad.nil?
  end

  def browser_work_pending?
    return true if browser_vad_pending?
    return false unless processing_options&.fetch("transcription", nil) == "browser"
    return true unless state_completed?

    progress = analysis_progress
    progress[:transcribed_count] < progress[:generated_count]
  end

  def browser_run_state
    return unless AiMaterials::BrowserRun.available? &&
      (processing_options&.fetch("transcription", nil) == "browser" || processing_options&.fetch("detection", nil) == "browser_vad")

    state = AiMaterials::BrowserRun.lease(self)&.fetch("state")
    return state if state == "ended"
    return unless browser_work_pending?

    state || "interrupted"
  end

  def two_stage_collection?
    processing_options&.fetch("collection_pipeline", nil) == "two_stage"
  end

  def status_json
    {
      id: id, source_id: source_id, source_name: source.name, destination_id: destination_id,
      output_folder_id: output_folder_id, state: state, error_code: error_code, split_stage: state_running? ? split_stage : nil,
      processing_options: processing_options&.slice("detection", "transcription", "gemini", "mode", "model", "collection_pipeline"),
      collection_review: AiMaterials::CollectionReview.status(id),
      browser_run_state: browser_run_state,
      browser_vad_pending: browser_vad_pending?,
      **batch_transcription_status,
      **(processing_options ? analysis_progress : {})
    }
  end
  def organizing_in_progress?
    return false unless processing_options
    return false if browser_run_state == "ended"
    return true if state_queued? || state_running?
    return false unless state_completed?

    progress = analysis_progress
    progress.fetch(:analysis_running) ||
      %w[waiting running applying].include?(AiMaterials::CollectionReview.status(id)&.fetch("state")) ||
      (processing_options["transcription"] == "browser" && progress.fetch(:transcribed_count) < progress.fetch(:generated_count))
  end

  private

  def batch_transcription_status
    return {} unless batch_transcription?

    states = ai_audio_transcription_batches.where(state: %w[failed quota_waiting]).distinct.pluck(:state, :retryable)
    failed = states.select { |state, _| state == "failed" }
    {
      analysis_waiting_for_quota: states.any? { |state, _| state == "quota_waiting" },
      transcription_retryable: failed.any? ? failed.any?(&:last) : nil
    }
  end

  def analysis_progress
    segments = ai_audio_segments.to_a
    analyses = segments.filter_map(&:ai_audio_analysis)
    summary = processing_options["gemini"]
    finished = analyses.count do |row|
      row.transcription_state == "succeeded" && (!summary || row.summary_state == "succeeded" || row.transcription.blank?)
    end
    failed = analyses.count do |row|
      row.transcription_state == "failed" || row.summary_state == "failed" ||
        (summary && row.transcription_state == "succeeded" && row.transcription.present? && row.summary_state == "idle" && !row.correction_requested)
    end
    {
      generated_count: segments.size, analyzed_count: finished, failed_count: failed,
      transcribed_count: analyses.count { |row| row.transcription_state == "succeeded" },
      naming_count: analyses.count { |row| row.summary_state == "succeeded" },
      analysis_running: analyses.any? do |row|
        two_stage_collection? ? %w[queued running].include?(row.transcription_state) : row.active?
      end
    }
  end
end
