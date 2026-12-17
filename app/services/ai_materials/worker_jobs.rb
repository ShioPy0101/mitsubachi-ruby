module AiMaterials
  class WorkerJobs
    LEASE = 15.minutes
    class InvalidLease < StandardError; end
    class InvalidOutput < StandardError; end
    class NotAuthorized < StandardError; end

    def prepare_folder!(job, source)
      folder = create_output_folder!(job, source, job.destination)
      source.update!(parent: folder, name: "000-#{source.name.sub(/\A000[-_](?=.)/, '')}")
      job.update!(output_folder: folder)
    end

    def claim
      BrowserRun.expire_stale!
      AiAudioJob.where(state: "running", lease_expires_at: ...Time.current)
        .update_all(state: "failed", error_code: "worker_timeout", lease_token: nil, lease_expires_at: nil, updated_at: Time.current)
      10.times do
        result = AiAudioJob.transaction do
          job = AiAudioJob.ready_to_split.order(:id).lock("FOR UPDATE SKIP LOCKED").first
          next :empty unless job

          begin
            source, = authorized_items!(job)
            source_path = AudioSource.source_path!(source)
          rescue ActiveRecord::RecordNotFound, AudioSource::Unsupported, AudioSource::TooLarge, BrowserVad::Invalid, NotAuthorized
            job.update!(state: "failed", error_code: "source_unavailable")
            next
          end
          job.update!(state: "running", split_stage: job.browser_vad ? "generating" : "detecting", lease_token: SecureRandom.uuid, lease_expires_at: LEASE.from_now)
          {
            id: job.id, organization_id: job.organization_id, source_path: source_path,
            lease_token: job.lease_token, browser_vad: job.browser_vad,
            split_options: split_options(job)
          }
        end
        return if result == :empty
        return result if result
      end
      nil
    end

    def mark_generating(job_id:, token:)
      job = AiAudioJob.find(job_id)
      job.with_lock do
        verify_lease!(job, token)
        authorized_items!(job)
        job.update!(split_stage: "generating")
      end
    end

    def complete(job_id:, token:, intervals:, files:)
      validate_outputs!(intervals, files)
      published = []
      committed = false
      job = AiAudioJob.find(job_id)
      job.with_lock do
        verify_lease!(job, token)
        source, destination, folder = authorized_items!(job, lock: true)
        AudioSource.source_path!(source)
        folder ||= create_output_folder!(job, source, destination) if intervals.any?
        segments = intervals.zip(files).map.with_index do |((start_ms, end_ms), file), index|
          segment = publish_segment!(job, folder, file, index + 1, published)
          saved = job.ai_audio_segments.create!(drive_item: segment, position: index + 1, start_ms: start_ms, end_ms: end_ms)
          if !job.batch_transcription? && job.processing_options&.fetch("transcription") == "cloud"
            SegmentAnalyses.new.enqueue_organized_cloud!(saved, job)
          end
          saved
        end
        BatchTranscription.new.enqueue!(job, segments) if job.batch_transcription?
        job.update!(state: "completed", output_folder: folder, lease_token: nil, lease_expires_at: nil)
        if intervals.empty? && (run = BrowserRun.lease(job)) && run["state"] == "active"
          BrowserRun.transition(job, "handoff", run.fetch("lease_token"))
        end
        AiAuditEvent.create!(organization: job.organization, actor_user_id: job.organization_membership.user_id,
          audio_job_id: job.id, event: "completed", operation: "split", details: { segment_count: intervals.length })
      end
      committed = true
    ensure
      published&.each { |path| FileUtils.rm_f(path) } unless committed
    end

    def fail(job_id:, token:)
      job = AiAudioJob.find(job_id)
      job.with_lock do
        verify_lease!(job, token)
        job.update!(state: "failed", error_code: "split_failed", lease_token: nil, lease_expires_at: nil)
        AiAuditEvent.create!(organization: job.organization, actor_user_id: job.organization_membership.user_id,
          audio_job_id: job.id, event: "failed", operation: "split", details: { reason: "split_failed" })
      end
    end

    private

    # 音声処理の値はジョブ作成時のスナップショット、長さ・区間数の上限は Ruby の今の値。
    # browser_transcription は maximum_segment_ms を読まない古い Go のために残す。
    def split_options(job)
      options = ProcessingOptions::DEFAULTS.merge(job.processing_options || {})
      browser = options["transcription"] == "browser"
      options.slice("bitrate_kbps", "minimum_silence_ms", "noise_db", "padding_ms")
        .merge("browser_transcription" => browser).merge(Limits.for_worker(browser_transcription: browser))
    end

    def create_output_folder!(job, source, destination)
      job.organization.drive_items.create!(
        parent: destination, owner_user: job.organization_membership.user,
        name: "#{source.name}_MP3_#{job.id}", item_type: :directory
      )
    end

    def verify_lease!(job, token)
      unless job.state_running? && job.lease_expires_at&.future? && job.lease_token.present? &&
          ActiveSupport::SecurityUtils.secure_compare(job.lease_token, token.to_s)
        raise InvalidLease
      end
    end

    def authorized_items!(job, lock: false)
      membership = job.organization_membership
      unless membership.active? && membership.organization_id == job.organization_id &&
          AccessPolicy.new(user: membership.user, organization: job.organization).enabled?
        raise NotAuthorized
      end
      scope = job.organization.drive_items.active
      scope = scope.lock if lock
      source = scope.find(job.source_id)
      if job.browser_vad
        BrowserVad.verify_source!(job.browser_vad, source)
      end
      destination = scope.directory.find(job.destination_id) if job.destination_id
      folder = scope.directory.find(job.output_folder_id) if job.output_folder_id
      [ source, destination, folder ]
    end

    def validate_outputs!(intervals, files)
      unless intervals.is_a?(Array) && files.is_a?(Array) && intervals.length == files.length && intervals.length <= Limits::MAX_SEGMENTS
        raise InvalidOutput
      end

      cursor = 0
      intervals.zip(files).each do |interval, file|
        unless interval.is_a?(Array) && interval.length == 2 &&
            file.is_a?(Hash) && file[:tempfile].is_a?(Tempfile) &&
            AudioSource::TYPES.fetch("mp3").include?(Marcel::MimeType.for(file[:tempfile]))
          raise InvalidOutput
        end

        start_ms, end_ms = interval
        unless start_ms.is_a?(Integer) && end_ms.is_a?(Integer) &&
            start_ms >= cursor && end_ms > start_ms && end_ms <= Limits::MAX_SOURCE_DURATION_MS
          raise InvalidOutput
        end

        cursor = end_ms
      end
    end

    def publish_segment!(job, folder, file, position, published)
      storage_key = "#{SecureRandom.uuid}.mp3"
      path = DriveItem.storage_root.join(DriveItem.storage_relative_path_for(storage_key))
      name = AiAudioSegment.provisional_name(position)
      upload = ActionDispatch::Http::UploadedFile.new(tempfile: file.fetch(:tempfile), filename: "#{name}.mp3", type: "audio/mpeg")
      staged = DriveItems::StoredFileInspector.copy_upload!(uploaded_file: upload, storage_path: path, filename: upload.original_filename, storage_key: storage_key)
      segment = job.organization.drive_items.create!(
        parent: folder, owner_user: job.organization_membership.user, name: name, item_type: :file,
        extension: "mp3", storage_key: storage_key, file_size: staged.byte_size,
        file_hash: staged.sha256, content_type: staged.content_type
      )
      staged.publish!
      published << path
      segment
    ensure
      staged&.cleanup_temporary!
    end
  end
end
