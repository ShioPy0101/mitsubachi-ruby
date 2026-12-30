module AiMaterials
  class WorkerJobs
    include MaterialPublishing

    LEASE = 15.minutes
    class InvalidLease < StandardError; end
    class InvalidOutput < StandardError; end
    class NotAuthorized < StandardError; end

    def prepare_folder!(job, source)
      folder = create_output_folder!(job, source, job.destination)
      if job.processing_options&.key?("folder_mode")
        source.update!(parent: folder)
      else
        source.update!(parent: folder, name: "000-#{source.name.sub(/\A000[-_](?=.)/, '')}")
      end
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
          job.update!(split_limits: job.effective_split_limits, source_sha256: source.file_hash, state: "running", split_stage: job.browser_vad ? "generating" : "detecting", lease_token: SecureRandom.uuid, lease_expires_at: LEASE.from_now)
          published = job.ai_audio_segments
          {
            id: job.id, organization_id: job.organization_id, source_path: source_path,
            lease_token: job.lease_token, browser_vad: job.browser_vad,
            split_options: split_options(job),
            # 中断した分割の続き。Go は同じ区間を作り直し、公開済みの分を飛ばして続きから送る。
            published_segments: published.count, published_until_ms: published.maximum(:end_ms) || 0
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
        job.update!(split_stage: "generating", lease_expires_at: LEASE.from_now)
      end
    end

    # 長い音声の区間は、Go が何回かに分けて送る（計算資源とリクエストの大きさを抑えるための内部の分割）。
    # 区間の境界は元音声全体の発話検出で決まり、送る単位には左右されない。受け取るたびにリースを延ばす。
    # 公開した区間は、分割が失敗しても残り、再試行のときに続きから処理する。
    #
    # deferred: 区間は候補で、ファイルは無い。素材は全体補正の後に作る（MaterialFinalization）。
    def append(job_id:, token:, offset:, intervals:, files:, recognition: nil, deferred: false, cuts: nil)
      raise InvalidOutput if intervals.empty?

      publish(job_id, token, offset, intervals, files, recognition, deferred, cuts) do |job, folder|
        job.update!(output_folder: folder, lease_expires_at: LEASE.from_now, **(deferred ? { material_phase: "candidates" } : {}))
      end
    end

    # 最後の部分を受け取り、分割を終える。offset の無い呼び出しは、全区間を1回で送る従来の形。
    def complete(job_id:, token:, intervals:, files:, offset: nil, recognition: nil, metrics: {}, transcription_batches: nil, deferred: false, cuts: nil)
      publish(job_id, token, offset, intervals, files, recognition, deferred, cuts) do |job, folder|
        segments = job.ai_audio_segments.order(:position).to_a
        # 区間が無ければ文字起こしも素材も無いので、そのまま終える。
        waiting = deferred && segments.any?
        job.update!(material_phase: "transcribing") if waiting
        if !job.batch_transcription? && job.processing_options&.fetch("transcription") == "cloud"
          segments.each { |segment| SegmentAnalyses.new.enqueue_organized_cloud!(segment, job) }
        end
        BatchTranscription.new.enqueue!(job, segments, transcription_batches) if job.batch_transcription?
        # 素材を待つ間は completed にしない。completed を見る閲覧・検索・全体補正に、ファイルの無い区間を渡さないため。
        # split_stage は画面が知っている値だけを使う。
        progress = waiting ? { state: "running", split_stage: "generating" } : { state: "completed" }
        job.update!(**progress, output_folder: folder, lease_token: nil, lease_expires_at: nil,
          source_duration_ms: metrics[:source_duration_ms] || job.browser_vad&.fetch("duration_ms", nil))
        if segments.empty? && (run = BrowserRun.lease(job)) && run["state"] == "active"
          BrowserRun.transition(job, "handoff", run.fetch("lease_token"))
        end
        details = { segment_count: segments.size, **AudioMetrics.split(job, metrics) }
        AiAuditEvent.create!(organization: job.organization, actor_user_id: job.organization_membership.user_id,
          audio_job_id: job.id, event: "completed", operation: "split", details: details)
        Rails.logger.info({ event: "audio_split.completed", organization_id: job.organization_id, audio_job_id: job.id, **details }.to_json)
      end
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

    # 命名のみのジョブと候補の区間はファイルを受け取らず、区間は元ファイルの範囲を指す（フォルダも作らない）。
    def publish(job_id, token, offset, intervals, files, recognition, deferred, cuts)
      job = AiAudioJob.find(job_id)
      ranges_only = job.naming_only? || deferred
      validate_files!(intervals, ranges_only ? nil : files)
      raise InvalidOutput if ranges_only && files.present?
      recognition = validate_recognition!(intervals, recognition)
      cuts = validate_cuts!(intervals, cuts)
      published = []
      committed = false
      job.with_lock do
        verify_lease!(job, token)
        # 候補とファイルを混ぜない。候補を受け取り始めたジョブと、文字起こしの後に進んだジョブの分割も受け付けない。
        raise InvalidOutput unless deferred ? MaterialFinalization.defers?(job) : job.material_phase.nil?

        DriveItems::LockPlan.new(organization: job.organization).lock_audio_placement! if job.processing_options&.key?("folder_mode")
        source, destination, folder = authorized_items!(job, lock: true)
        AudioSource.source_path!(source)
        start = validate_part!(job, offset, intervals)
        folder ||= create_output_folder!(job, source, destination) if intervals.any? && !ranges_only && job.processing_options&.fetch("folder_mode", nil) != "none"
        # 生成した素材もテナントの使用量に数える。素材ごとではなく、受け取った分をまとめて確かめる。
        DriveItems::StorageQuota.new(job.organization).reserve!(files.sum { |file| file[:tempfile].size }) if intervals.any? && !ranges_only
        intervals.zip(ranges_only ? [] : files, recognition, cuts).each.with_index(start + 1) do |((start_ms, end_ms), file, ranges, cut), position|
          item = ranges_only ? source : publish_segment!(job, folder || destination, file, position, published)
          job.ai_audio_segments.create!(drive_item: item, position: position, start_ms: start_ms, end_ms: end_ms,
            recognition_ranges: ranges, **(deferred && cut && position > 1 ? { may_continue: cut["may_continue"], silence_before_ms: cut["silence_ms"] } : {}))
        end
        yield job, folder
      end
      committed = true
    rescue DriveItems::StorageQuota::Exceeded => error
      # 書き込みは取り消されている。容量は再試行だけでは戻らないので、理由を残してここで終える。公開済みの素材は残り、
      # 空きができた後の再試行で続きから進む。
      fail_for_storage!(job, token, error)
      raise
    ensure
      published&.each { |path| FileUtils.rm_f(path) } unless committed
    end

    # 音声処理の値はジョブ作成時のスナップショット、長さ・区間数の上限もジョブのスナップショット。
    # browser_transcription は maximum_segment_ms を読まない古い Go のために残す。
    # AI認識用の範囲は、それを文字起こしに使うジョブ（素材をまとめて送る文字起こし）にだけ求める。
    def split_options(job)
      options = ProcessingOptions::DEFAULTS.merge(job.processing_options || {})
      browser = options["transcription"] == "browser"
      split = options.slice("bitrate_kbps", "minimum_silence_ms", "noise_db", "padding_ms")
        .merge("browser_transcription" => browser).merge(Limits.for_worker(browser_transcription: browser, split_limits: job.effective_split_limits))
      split = split.merge("naming_only" => true) if job.naming_only?
      # クラウドの文字起こし（まとめて送る方式・Whisper）は AI認識用の範囲だけを送る。
      split = split.merge(RecognitionRanges.split_options) if options["transcription"] == "cloud"
      # まとめて送る方式では、Go が録音の範囲から文字起こしの要求を計画し、分割の完了と一緒に送る。
      split = split.merge("plan_transcription" => true, "maximum_pause_ms" => job.maximum_pause_ms) if job.batch_transcription?
      # 対応する Go は、尋ねる境界があれば区間を候補として送る。無いときと知らない Go は、これまでどおりファイルを送る。
      MaterialFinalization.defers?(job) ? split.merge("defer_materials" => true) : split
    end

    # 区間ごとの AI認識用の範囲。送られなかったときは区間の数だけ nil（素材全体を送る）。
    def validate_recognition!(intervals, recognition)
      return Array.new(intervals.length) if recognition.nil?
      raise InvalidOutput unless recognition.is_a?(Array) && recognition.length == intervals.length

      intervals.zip(recognition).map do |(start_ms, end_ms), ranges|
        RecognitionRanges.validate!(ranges, end_ms - start_ms)
      end
    rescue RecognitionRanges::Invalid
      raise InvalidOutput
    end

    # 候補ごとの、直前の候補との間（録音の最初は null）。結合してよいかを尋ねる境界は Go が決める。
    # 送られなければ、どの境界も尋ねない。
    def validate_cuts!(intervals, cuts)
      return Array.new(intervals.length) if cuts.nil?

      valid = cuts.is_a?(Array) && cuts.length == intervals.length && cuts.all? do |cut|
        cut.nil? || (cut.is_a?(Hash) && [ true, false ].include?(cut["may_continue"]) && cut["silence_ms"].is_a?(Integer) && cut["silence_ms"] >= 0)
      end
      raise InvalidOutput unless valid

      cuts
    end

    # 公開済みの区間の続きであることを確かめ、最初の区間の位置（0 始まり）を返す。
    def validate_part!(job, offset, intervals)
      published = job.ai_audio_segments
      count = published.count
      raise InvalidOutput unless (offset.nil? && count.zero?) || offset.eql?(count)
      limits = job.effective_split_limits
      raise InvalidOutput if count + intervals.length > limits.fetch("max_segments")

      cursor = published.maximum(:end_ms) || 0
      intervals.each do |start_ms, end_ms|
        raise InvalidOutput unless start_ms >= cursor && end_ms > start_ms && end_ms <= limits.fetch("max_source_duration_ms")

        cursor = end_ms
      end
      count
    end
  end
end
