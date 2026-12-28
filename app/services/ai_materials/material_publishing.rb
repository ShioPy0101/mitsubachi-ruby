module AiMaterials
  # 分割（WorkerJobs）と、文字起こしの後の素材の生成（MaterialFinalization）が共有する、リース・認可・ファイルの登録。
  # どちらも Go が作ったファイルを同じ条件で受け取り、同じ名前と場所に登録する。
  module MaterialPublishing
    private

    def fail_for_storage!(job, token, error)
      job.with_lock do
        verify_lease!(job, token)
        code = DriveItems::StorageQuota::CODE.to_s
        job.update!(state: "failed", error_code: code, lease_token: nil, lease_expires_at: nil)
        AiAuditEvent.create!(organization: job.organization, actor_user_id: job.organization_membership.user_id,
          audio_job_id: job.id, event: "failed", operation: "split", details: { reason: code, **error.details })
      end
    end

    def create_output_folder!(job, source, destination)
      name = "#{source.name}_MP3_#{job.id}"
      if job.processing_options&.key?("folder_mode")
        name = DriveItems::NameConflict.new(organization: job.organization, parent_id: destination&.id,
          name: source.name, extension: nil).details.fetch(:suggested_name)
      end
      job.organization.drive_items.create!(
        parent: destination, owner_user: job.organization_membership.user,
        name: name, item_type: :directory
      )
    end

    def verify_lease!(job, token)
      unless job.state_running? && job.lease_expires_at&.future? && job.lease_token.present? &&
          ActiveSupport::SecurityUtils.secure_compare(job.lease_token, token.to_s)
        raise WorkerJobs::InvalidLease
      end
    end

    def authorized_items!(job, lock: false)
      membership = job.organization_membership
      unless membership.active? && membership.organization_id == job.organization_id &&
          AccessPolicy.new(user: membership.user, organization: job.organization).enabled?
        raise WorkerJobs::NotAuthorized
      end
      scope = job.organization.drive_items.active
      scope = scope.lock if lock
      source = scope.find(job.source_id)
      raise WorkerJobs::NotAuthorized if job.source_sha256.present? && job.source_sha256 != source.file_hash
      if job.browser_vad
        BrowserVad.verify_source!(job.browser_vad, source)
      end
      destination = scope.directory.find(job.destination_id) if job.destination_id
      folder = scope.directory.find(job.output_folder_id) if job.output_folder_id
      if job.processing_options&.key?("folder_mode") && source.parent_id != (folder&.id || destination&.id)
        raise WorkerJobs::NotAuthorized
      end
      [ source, destination, folder ]
    end

    # files が nil のときは区間だけを確かめる（命名のみ）。
    def validate_files!(intervals, files)
      unless intervals.is_a?(Array) && (files.nil? || (files.is_a?(Array) && intervals.length == files.length))
        raise WorkerJobs::InvalidOutput
      end

      intervals.each_with_index do |interval, index|
        file = files&.at(index)
        unless interval.is_a?(Array) && interval.length == 2 && interval.all?(Integer) &&
            (files.nil? || (file.is_a?(Hash) && file[:tempfile].is_a?(Tempfile) &&
              AudioSource::TYPES.fetch("mp3").include?(Marcel::MimeType.for(file[:tempfile]))))
          raise WorkerJobs::InvalidOutput
        end
      end
    end

    # title: 全体補正で決まった題名。素材を補正の後に作るときに渡し、補正の反映（CollectionReview#apply）が付ける名前と同じ形にする。
    def publish_segment!(job, folder, file, position, published, title: nil)
      storage_key = "#{SecureRandom.uuid}.mp3"
      path = DriveItem.storage_root.join(DriveItem.storage_relative_path_for(storage_key))
      name = title ? format("%03d-%s", position, title) : AiAudioSegment.provisional_name(position)
      if title || job.processing_options&.key?("folder_mode")
        name = "#{job.source.name.truncate_bytes(200, omission: '')}_#{name}" unless title
        name = DriveItems::NameConflict.new(organization: job.organization, parent_id: folder&.id,
          name: name, extension: "mp3").details.fetch(:suggested_name)
      end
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
