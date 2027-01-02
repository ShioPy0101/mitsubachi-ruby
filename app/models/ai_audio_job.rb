class AiAudioJob < ApplicationRecord
  enum :state, { queued: "queued", running: "running", completed: "completed", failed: "failed" }, prefix: true

  belongs_to :organization
  belongs_to :organization_membership
  # 入れ替え中の古い Rails が作ったジョブと、親の無いテストデータには無い。
  belongs_to :ai_audio_submission, optional: true
  belongs_to :source, class_name: "DriveItem"
  belongs_to :destination, class_name: "DriveItem", optional: true
  belongs_to :output_folder, class_name: "DriveItem", optional: true
  # Destroy batches before the generated segments and their analysis records.
  has_many :ai_audio_transcription_batches, dependent: :destroy
  has_many :ai_audio_segments, dependent: :destroy
  has_many :ai_audio_transcript_words, dependent: :delete_all
  has_many :ai_audio_transcript_sentences, dependent: :delete_all
  has_many :ai_audio_transcript_edits, dependent: :destroy

  # 処理の入口で絞る。親の無いジョブはドライブ統合型で始めたもの。
  scope :processed_by, ->(mode) {
    submissions = AiAudioSubmission.where(processing_mode: mode).select(:id)
    mode == "drive" ? where(ai_audio_submission_id: nil).or(where(ai_audio_submission_id: submissions)) : where(ai_audio_submission_id: submissions)
  }

  # 一括文字起こしのジョブで、素材のファイルを全体補正の後に作るときの段階（AiMaterials::MaterialFinalization）。
  #   candidates   … 無音で求めた区間（候補）を受け取っている途中
  #   transcribing … 候補がそろい、文字起こしと全体補正を待っている。state は running のまま、リースは持たない
  #   finalizing   … 区間を確定し、素材のファイルを作っている（失敗すれば state は failed になり、ここから再試行する）
  #   finalized    … 素材ができた。state は completed
  # NULL は候補を経ないジョブで、分割と同時にファイルを作る。
  MATERIAL_PHASES = %w[candidates transcribing finalizing finalized].freeze

  # 分割（区間の検出）がまだ終わっていないジョブ。文字起こしを待つ候補の区間は、分割を終えたものとして扱う。
  scope :preparing, -> { where(state: %w[queued running]).where("material_phase IS NULL OR material_phase = 'candidates'") }
  scope :awaiting_materials, -> { where(material_phase: %w[transcribing finalizing]) }

  # 区間が確定しておらず、素材のファイルもまだ揃っていない。
  def materials_pending?
    %w[candidates transcribing finalizing].include?(material_phase)
  end

  # 区間が決まり、文字起こしを進めてよいジョブか。候補の区間を文字起こしする間、state は completed にならない。
  def transcribable?
    state_completed? || (state_running? && material_phase == "transcribing")
  end

  # 人がやり直して処理が動き出したときに、やり直しと同じ transaction の中で呼ぶ。次に終わったときに、もう一度知らせる。
  def await_completion_notice!
    AiAudioSubmission.where(id: ai_audio_submission_id).update_all(completion_notified_at: nil)
  end

  def processing_mode
    ai_audio_submission&.processing_mode || "drive"
  end

  # 命名のみ：元の素材を分割・再エンコードせず、ファイル全体の内容から元ファイルの名前だけを変える。
  # 区間は文字起こしの単位として元ファイルの範囲を指し、新しいファイルは作らない。
  def naming_only?
    processing_options&.fetch("naming_only", false) == true
  end

  def keep_names?
    processing_options&.fetch("keep_names", false) == true
  end

  # 素材や元音声を入れるフォルダを作らないジョブか。folder_mode の無い従来のジョブは作る（命名のみを除く）。
  def folderless?
    AiMaterials::ProcessingOptions::FOLDERLESS_MODES.include?(processing_options&.fetch("folder_mode", nil))
  end

  # 保存先を、内容に合う既存のフォルダから選ぶジョブか（AiMaterials::AutoPlacement）。
  def places_by_content?
    processing_options&.fetch("folder_mode", nil) == "existing"
  end

  def batch_transcription?
    cloud_transcription_provider == "gemini_transcribe" && processing_options&.fetch("transcription", nil) == "cloud"
  end
  scope :ready_to_split, -> {
    ready = preparing.where(state: "queued").where(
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

  def effective_split_limits
    split_limits || AiMaterials::Limits.current_split_limits
  end

  def audio_speed
    effective_split_limits.fetch("audio_speed", 1.0)
  end

  # 文字起こしに送る音声で、離れた範囲の間に入れる無音の上限。この設定ができる前に始めたジョブは値を持たず、
  # 当時と同じ一律の長さにする。
  def maximum_pause_ms
    effective_split_limits.fetch("maximum_pause_ms", AiMaterials::BatchTranscription::PAUSE_MS)
  end

  def status_json
    {
      id: id, submission_id: submission_id, processing_mode: processing_mode, source_id: source_id, source_name: source.name, destination_id: destination_id,
      output_folder_id: output_folder_id, state: state, error_code: error_code, split_stage: state_running? ? split_stage : nil, material_phase: material_phase,
      processing_options: processing_options&.slice("detection", "transcription", "gemini", "mode", "model", "collection_pipeline", "proper_noun_correction", "auto_tagging", "naming_only", "keep_names", "folder_mode"),
      collection_review: AiMaterials::CollectionReview.status(id),
      browser_run_state: browser_run_state,
      browser_vad_pending: browser_vad_pending?,
      split_limits: effective_split_limits,
      quota_wait_cancelled: quota_wait_cancelled?,
      **batch_transcription_status,
      **(processing_options ? analysis_progress : {})
    }
  end
  # 利用枠の回復待ちを取り消した工程が残っている（失敗ではない）。再試行すると消える。
  def quota_wait_cancelled?
    AiAudioAnalysis.joins(:ai_audio_segment).where(ai_audio_segments: { ai_audio_job_id: id },
      error_code: AiMaterials::QuotaWaitCancel::CODE).exists? ||
      AiMaterials::CollectionReview.status(id)&.fetch("error_code", nil) == "review_cancelled"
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
    wait = quota_wait
    return { quota_wait: wait } unless batch_transcription?

    failed = ai_audio_transcription_batches.where(state: "failed").distinct.pluck(:retryable)
    {
      waiting_for_submission: processing_mode == "batch" && ai_audio_transcription_batches.exists?(state: "queued", dispatch_group: nil),
      analysis_waiting_for_quota: wait&.fetch(:stages)&.include?("transcription") || false,
      transcription_retryable: failed.empty? ? nil : failed.any?,
      quota_wait: wait
    }
  end

  # Work held until a provider quota recovers. It resumes by itself; it is not
  # a failure. Stages: transcription (batches or segment analyses), naming
  # (segment summaries), review (the collection review).
  def quota_wait(now = Time.current)
    waits = {}
    if batch_transcription?
      resumes = ai_audio_transcription_batches.where(state: "quota_waiting").minimum(:available_at)
      waits["transcription"] = resumes if resumes
    end
    analyses = AiAudioAnalysis.joins(:ai_audio_segment).where(ai_audio_segments: { ai_audio_job_id: id }, error_code: "quota_waiting")
    { "transcription" => :transcription_state, "naming" => :summary_state }.each do |stage, column|
      resumes = analyses.where(column => "queued").minimum(:available_at)
      waits[stage] = [ waits[stage], resumes ].compact.min if resumes
    end
    review = AiMaterials::CollectionReview.status(id)&.fetch("resumes_at", nil)
    waits["review"] = review.is_a?(String) ? Time.zone.parse(review) : review if review
    return if waits.empty?

    { stages: waits.keys, resumes_at: [ waits.values.min, now ].max.utc.iso8601 }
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
