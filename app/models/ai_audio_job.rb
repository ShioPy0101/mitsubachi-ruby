class AiAudioJob < ApplicationRecord
  RETRYABLE_SPLIT_ERRORS = %w[browser_vad_failed split_failed worker_timeout].freeze
  NON_RETRYABLE_ERRORS = %w[source_unavailable retry_limit gateway_authentication_failed].freeze

  enum :state, { queued: "queued", running: "running", completed: "completed", failed: "failed" }, prefix: true

  belongs_to :organization
  belongs_to :organization_membership
  belongs_to :source, class_name: "DriveItem"
  belongs_to :destination, class_name: "DriveItem", optional: true
  belongs_to :output_folder, class_name: "DriveItem", optional: true
  has_many :ai_audio_segments, dependent: :destroy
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
    progress = processing_options ? analysis_progress : {}
    review = AiMaterials::CollectionReview.status(id) if processing_options.nil? || processing_options["gemini"]
    browser_state = browser_run_state
    {
      id: id, source_id: source_id, source_name: source.name, destination_id: destination_id,
      output_folder_id: output_folder_id, state: state, error_code: error_code, split_stage: split_stage.presence,
      processing_options: processing_options&.slice("detection", "transcription", "gemini", "mode", "model", "collection_pipeline"),
      collection_review: review,
      browser_run_state: browser_state,
      browser_vad_pending: browser_vad_pending?,
      failure: processing_failure(progress.delete(:failed_analyses), review, browser_state),
      **progress
    }
  end

  def split_retryable?
    state_failed? && RETRYABLE_SPLIT_ERRORS.include?(error_code)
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

  def processing_failure(analyses, review, browser_state)
    if state_failed?
      stage = error_code == "browser_vad_failed" || split_stage == "detecting" ? "detection" : "split"
      return { stage: stage, code: error_code || "split_failed", retryable: split_retryable? }
    end
    if browser_state == "interrupted" && error_code == "browser_processing_failed"
      event = AiAuditEvent.where(audio_job_id: id, event: "failed").order(id: :desc)
        .find_by("details->>'execution_mode' IN ('browser', 'fast', 'standard')")
      return { stage: browser_vad_pending? ? "detection" : "transcription", code: event&.details&.fetch("reason", nil) || error_code,
               retryable: true }
    end
    failed_transcriptions = Array(analyses).select { |row| row.transcription_state == "failed" }
    if failed_transcriptions.any?
      return analysis_failure("transcription", failed_transcriptions)
    end
    if review&.fetch("state") == "failed"
      code = review.fetch("error_code").presence || "collection_review_failed"
      return { stage: "collection", code: code, retryable: NON_RETRYABLE_ERRORS.exclude?(code) }
    end
    analysis_failure("summary", analyses) if analyses&.any?
  end

  def analysis_failure(stage, analyses)
    retryable = analyses.find { |row| NON_RETRYABLE_ERRORS.exclude?(row.error_code) }
    { stage: stage, code: (retryable || analyses.first).error_code || "analysis_failed", retryable: retryable.present? }
  end

  def analysis_progress
    segments = ai_audio_segments.to_a
    transcribes = processing_options["transcription"] != "none"
    analyses = transcribes ? segments.filter_map(&:ai_audio_analysis) : []
    summary = transcribes && processing_options["gemini"]
    finished = analyses.count do |row|
      row.transcription_state == "succeeded" && (!summary || row.summary_state == "succeeded" || row.transcription.blank?)
    end
    failed = analyses.select do |row|
      row.transcription_state == "failed" || (summary && (row.summary_state == "failed" ||
        (row.transcription_state == "succeeded" && row.transcription.present? && row.summary_state == "idle" && !row.correction_requested)))
    end
    {
      generated_count: segments.size, analyzed_count: finished, failed_count: failed.size, failed_analyses: failed,
      transcribed_count: analyses.count { |row| row.transcription_state == "succeeded" },
      naming_count: analyses.count { |row| row.summary_state == "succeeded" },
      analysis_running: analyses.any? do |row|
        summary && !two_stage_collection? ? row.active? : %w[queued running].include?(row.transcription_state)
      end
    }
  end
end
