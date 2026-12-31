module AiMaterials
  # AI素材整理の開始。ドライブ統合型と一括処理型の入口が共有し、検証・登録・監査を1か所で行う。
  #
  # mode は呼び出す API が決める固定の値で、リクエストの内容からは受け取らない。入口を閉じたポリシーを
  # 別の入口から迂回させないため。同じ送信IDの再送は、登録済みのジョブをそのまま返す（回数にも数えない）。
  class StartSubmission
    UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i

    # 受け付けられない開始。コントローラーがそのまま API のエラーにする。
    class Rejected < StandardError
      attr_reader :code, :status, :details

      def initialize(code, message, status, details: {})
        super(message)
        @code = code
        @status = status
        @details = details
      end
    end

    def self.valid_id?(id)
      id.is_a?(Integer) && id.positive? && id <= 9_223_372_036_854_775_807
    end

    def self.valid_token?(token)
      token.is_a?(String) && UUID.match?(token)
    end

    # @param input [Hash] リクエスト本文
    # @return [Array<AiAudioJob>] 登録した、または登録済みのジョブ
    def initialize(user:, membership:, organization:, mode:, input:)
      @user = user
      @membership = membership
      @organization = organization
      @mode = mode
      @input = input
    end

    def call
      prepare!
      @membership.with_lock { existing_jobs || create_jobs! }
    rescue SubmissionQuota::Exceeded => error
      raise Rejected.new(:batch_submission_limit, SubmissionQuota::MESSAGE, :too_many_requests, details: error.details)
    end

    private

    def batch?
      @mode == "batch"
    end

    # 書き込む前に決まる検証。ここで拒んだものは回数に数えない。
    def prepare!
      setting = AiSystemSetting.current
      @split_limits = setting.split_settings_json.stringify_keys
      @max_sources = batch? ? @organization.ai_usage_policy.batch_max_sources : setting.limits_json.fetch(:max_sources)
      ids = @input["source_ids"]
      raw_destination = @input["destination_id"]
      @submission_id = @input["submission_id"]
      unless ids.is_a?(Array) && ids.length.between?(1, @max_sources) && ids.all? { |id| self.class.valid_id?(id) } &&
          (raw_destination.nil? || self.class.valid_id?(raw_destination)) && self.class.valid_token?(@submission_id)
        raise Rejected.new(:bad_request, "素材と保存先を指定してください", :bad_request)
      end
      # 一括処理は素材ごとに元のフォルダへ保存する（別のフォルダの素材を一度に扱えるように）。
      if batch? && (raw_destination || !@input["settings"].is_a?(Hash) || !@input["settings"].key?("folder_mode"))
        raise ProcessingOptions::Invalid
      end

      @source_ids = ids.uniq
      @organize = batch? || @input["organize"] == true
      @destination = @organization.drive_items.active.directory.find(raw_destination) if raw_destination
      @sources = @organization.drive_items.active.find(@source_ids)
      @sources.each { |source| AudioSource.source_path!(source) }
      policy = AccessPolicy.new(user: @user, organization: @organization)
      unless policy.can_start?(@mode)
        raise Rejected.new(:forbidden, "この組織でAI素材整理を実行できません", :forbidden)
      end

      @settings = @input["settings"] if @organize
      @options = ProcessingOptions.for_run(policy, @settings)
      if @settings && @options["gemini"] && !CollectionReview.available?
        raise Rejected.new(:review_unavailable, "全体補正の準備ができていません", :service_unavailable)
      end
      if @options["folder_mode"] == "existing" && !CollectionReview.two_stage_available?
        raise Rejected.new(:review_unavailable, "保存先の振り分けの準備ができていません", :service_unavailable)
      end
      @lease = browser_lease
      raise ProcessingOptions::Invalid if @options["routing"] && (@destination.nil? || batch?)
      # 命名のみは元ファイルをその場で改名するだけなので、保存先を持たない。
      @naming_only = @options["naming_only"] == true
      raise ProcessingOptions::Invalid if @naming_only && @destination && !@options.key?("folder_mode")

      check_storage! unless @naming_only
      @vad = @input["browser_vad"]
      if (!@vad.nil? && !browser_vad?) || (@vad.nil? && browser_vad? && !@organize)
        raise Rejected.new(:invalid_browser_vad, "組織の発話検出設定と処理結果が一致しません", :unprocessable_content)
      end
      @vad_results = @vad.nil? ? {} : validate_browser_vad!
    end

    # 素材を1つも保存できない組織では、文字起こしの枠や一括処理の回数を使う前に知らせる。
    # 生成する素材の大きさは分割するまで分からないので、足りるかは保存のたびに確かめる。
    def check_storage!
      DriveItems::StorageQuota.new(@organization).check!(1)
    rescue DriveItems::StorageQuota::Exceeded => error
      raise Rejected.new(DriveItems::StorageQuota::CODE, error.message, :unprocessable_content, details: error.details)
    end

    def browser_vad?
      @options["detection"] == "browser_vad"
    end

    def browser_lease
      return unless @settings && (@options["transcription"] == "browser" || browser_vad?)

      lease = @input["browser_lease"]
      raise ProcessingOptions::Invalid unless self.class.valid_token?(lease)
      unless BrowserRun.available?
        raise Rejected.new(:browser_unavailable, "ブラウザ処理の準備ができていません", :service_unavailable)
      end

      lease
    end

    def validate_browser_vad!
      raise BrowserVad::Invalid unless @vad.is_a?(Hash) && @vad.keys.sort == @sources.map { |item| item.id.to_s }.sort

      @sources.to_h do |source|
        [ source.id, BrowserVad.validate!(@vad.fetch(source.id.to_s), source, limits: @split_limits) ]
      end
    end

    def jobs
      AiAudioJob.where(organization: @organization, organization_membership: @membership)
    end

    # 同じ送信IDで登録済みのジョブ。同じ内容なら冪等に返し、違う内容なら別の操作として拒む。
    def existing_jobs
      existing = jobs.where(submission_id: @submission_id).includes(:ai_audio_submission).order(:source_id).to_a
      return if existing.empty?

      same = existing.map(&:source_id) == @source_ids.sort && existing.all? do |job|
        job.processing_mode == @mode && job.processing_options &&
          (batch? || @organize && !@settings || job.destination_id == @destination&.id) &&
          (!@settings || job.processing_options.except("collection_pipeline") == @options) &&
          ((@organize && @vad.nil?) || job.browser_vad == @vad_results[job.source_id])
      end
      raise Rejected.new(:conflict, "送信IDが別の操作で使用されています", :conflict) unless same

      existing
    end

    def create_jobs!
      # 分割は推論枠を消費しないが、同じメンバーの保留ジョブで滞留しないよう上限を設ける。
      # 上限の値が入口ごとに違うので、保留も入口ごとに数える。
      waiting = jobs.processed_by(@mode).preparing.count { |job| job.browser_run_state != "ended" }
      if waiting + @sources.size > @max_sources
        raise Rejected.new(:too_many_audio_jobs, "処理待ちの音声素材が上限に達しました", :too_many_requests)
      end

      lock_items!
      running = AiAudioJob.where(organization: @organization, source_id: @sources.map(&:id))
        .includes(ai_audio_segments: :ai_audio_analysis).to_a
      if running.any?(&:organizing_in_progress?)
        raise Rejected.new(:already_organizing, "選択した音声には処理中の素材が含まれています", :conflict)
      end

      submission = create_submission!
      options = @organize && @options["gemini"] && CollectionReview.two_stage_available? ? @options.merge("collection_pipeline" => "two_stage") : @options
      provider = @organization.ai_usage_policy.cloud_transcription_provider
      @sources.map { |source| create_job!(submission, source, options, provider) }
    end

    # 同じユーザーの並行リクエストはメンバーの行のロックで直列化し、処理中の同一素材を再登録しない。
    def lock_items!
      plan = DriveItems::LockPlan.new(organization: @organization)
      plan.lock_audio_placement! if @options.key?("folder_mode")
      if batch?
        # 素材ごとに親が違う。親と素材をまとめて ID 順にロックし、ロックした後の親をその素材の保存先にする。
        parents = @organization.drive_items.where(id: @sources.filter_map(&:parent_id).uniq).to_a
        plan.lock_items_by_id!([ *parents, *@sources ])
        @parents = parents.select { |parent| parent.directory? && parent.deleted_at.nil? && parent.purged_at.nil? }.index_by(&:id)
        raise ActiveRecord::RecordNotFound if @sources.any? { |source| source.deleted_at.present? || (source.parent_id && !@parents.key?(source.parent_id)) }
      elsif @destination
        plan.lock_active_parent_with_items!(@destination.id, @sources)
      else
        @sources.sort_by(&:id).each(&:lock!)
      end
      if !batch? && @options.key?("folder_mode") && @sources.any? { |source| source.parent_id != @destination&.id }
        raise ProcessingOptions::Invalid
      end
    end

    def create_submission!
      now = Time.current
      attributes = { organization: @organization, organization_membership: @membership, submission_id: @submission_id,
        processing_mode: @mode, started_at: now, requested_settings: requested_settings,
        policy_snapshot: @organization.ai_usage_policy.run_snapshot }
      if batch?
        SubmissionQuota.new(@organization, now: now).admit!
        settings = @organization.ai_usage_policy.batch_settings
        attributes.merge!(settings.slice("request_max_audio_ms", "request_max_recordings", "preparation_timeout_ms").symbolize_keys)
      end
      submission = AiAudioSubmission.create!(attributes)
      if batch?
        AiAuditEvent.create!(organization: @organization, actor_user: @user, event: "started", operation: "batch_submission",
          details: { submission_id: @submission_id, source_count: @sources.size, **SubmissionQuota.new(@organization, now: now).usage })
      end
      submission
    end

    # 利用者がこの開始で指定した値だけを、そのまま残す。ジョブの processing_options は組織の設定と合わせた結果で、
    # ブラウザ処理の再開で書き換わることもあるため、何を指定したかはそこからは分からない。
    # ここに来る settings は ProcessingOptions.for_run で検証済みで、知らない項目を含まない。
    def requested_settings
      { "settings" => @settings, "organize" => @organize, "destination_id" => @destination&.id,
        "browser_vad_supplied" => !@vad.nil?, "start_paused" => @input["start_paused"] == true }
    end

    def destination_id_for(source)
      return source.parent_id if batch? || (@organize && !@settings)

      @destination&.id
    end

    def create_job!(submission, source, options, provider)
      job = AiAudioJob.create!(organization: @organization, organization_membership: @membership, ai_audio_submission: submission,
        submission_id: @submission_id, source: source, destination_id: destination_id_for(source),
        browser_vad: @vad_results[source.id], processing_options: options, split_limits: @split_limits,
        cloud_transcription_provider: provider)
      if @lease
        BrowserRun.register(job, @lease)
        BrowserRun.transition(job, "pause", @lease) if @input["start_paused"] == true
      end
      if @organize && (@options.key?("folder_mode") ? !job.folderless? : !@naming_only)
        WorkerJobs.new.prepare_folder!(job, source)
      end
      job.update!(state: "completed") if @naming_only && options["transcription"] == "none"
      CollectionReview.enqueue(job) if @organize && options["gemini"]
      AiAuditEvent.create!(organization: @organization, actor_user: @user,
        audio_job_id: job.id, event: "queued", operation: "split",
        details: { method: browser_vad? ? "browser_vad" : "ffmpeg", source_id: source.id, segment_count: job.browser_vad&.fetch("segment_count") })
      job
    end
  end
end
