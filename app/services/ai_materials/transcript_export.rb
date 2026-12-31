module AiMaterials
  # 音声区間のダウンロード。発行（issue!）、利用者への配信の許可（authorize!）、生成側（Go）の引き取り（claim!）の順に進む。
  #
  # 発行しただけのもの、許可した後に Go が混雑などで断ったものは配信されないので、ファイルアクセス履歴は claim! で残す。
  # 権限は許可から引き取りまでの間にも変わるので、claim! でもう一度確かめる。
  module TranscriptExport
    class Invalid < StandardError; end
    # 履歴を残せないので配信しない。
    class AuditFailed < StandardError; end

    ACCESS_LOG_ACTION = "download_audio_segments"
    # ファイルアクセス履歴に残す利用者の接続元。引き取りは Go からの内部通信なので、許可したときの値を使う。
    Origin = Data.define(:remote_ip, :user_agent, :request_id)
    # 素材区間は数百件になりうる（最大 5 時間の録音）。既定ではその全部を選んでダウンロードする。
    MAX_SELECTION = 5000
    # 再生画面の「音量を自動調整」の倍率（dB、0 は元の音量）。音声全体の最大振幅から求めた 1 つの値。
    MAX_GAIN_DB = 30
    # 出力するチャンネル構成（source は元のまま）と、モノラル・ステレオにするときに使う側。
    CHANNEL_OUTPUTS = %w[source mono stereo].freeze
    CHANNEL_USES = %w[both left right].freeze
    MAX_DURATION_MS = 12.hours.in_milliseconds.to_i
    MAX_PADDING_MS = 30_000
    TTL = 5.minutes
    module_function

    def issue!(query:, job:, user:, ids:, before_ms:, after_ms:, selection: "spans", gain_db: 0, channel_output: "source", channel_use: "both")
      raise Invalid unless [ before_ms, after_ms ].all? { |ms| ms.is_a?(Integer) && ms.between?(0, MAX_PADDING_MS) }
      raise Invalid unless gain_db.is_a?(Numeric) && gain_db.finite? && gain_db.between?(-MAX_GAIN_DB, MAX_GAIN_DB)
      raise Invalid unless CHANNEL_OUTPUTS.include?(channel_output) && CHANNEL_USES.include?(channel_use)
      # 元の構成のまま片側だけを使う、という指定には意味が無い。
      raise Invalid if channel_output == "source" && channel_use != "both"
      raise Invalid unless query.source_verified?(job)

      duration = job.source_duration_ms
      if selection == "source"
        # 素材の ID や余白に依存せず、未発話区間も含めた元音声全体を1区間として書き出す。
        raise Invalid unless (ids.nil? || ids == []) && before_ms.zero? && after_ms.zero?
        ranges = [ [ 0, duration ] ]
        selected_count = 1
      else
        raise Invalid unless ids.is_a?(Array) && ids.size.between?(1, MAX_SELECTION) && ids.all? { |id| id.is_a?(Integer) && id.positive? } && ids.uniq == ids
        groups = case selection
        when "materials" then query.selected_materials(job, ids)
        when "sentences" then query.selected_sentences(job, ids)
        when "spans" then query.groups(job, query.leaders(job).where(id: ids).to_a)
        else raise Invalid
        end
        raise Invalid unless groups.size == ids.size
        raise Invalid unless groups.all? { |group| group[:downloadable] }
        ranges = TranscriptWords.merge_ranges(groups.flat_map { |group| group[:source_ranges] }.map do |start_ms, end_ms|
          [ [ 0, start_ms - before_ms ].max, [ duration, end_ms + after_ms ].min ]
        end)
        selected_count = ids.size
      end
      total = ranges.sum { |start_ms, end_ms| end_ms - start_ms }
      raise Invalid unless ranges.size.between?(1, MAX_SELECTION) && total.between?(1, MAX_DURATION_MS) && ranges.all? { |start_ms, end_ms| end_ms > start_ms }

      token = SecureRandom.hex(32)
      AiAudioExportRequest.where(expires_at: ..Time.current).delete_all
      AiAudioExportRequest.create!(ai_audio_job: job, user: user, token_digest: digest(token), ranges: ranges,
        selected_count: selected_count, gain_db: gain_db.to_f.round(3), channel_output: channel_output, channel_use: channel_use, expires_at: TTL.from_now)
      { token: token, duration_ms: total }
    end

    # @param origin [ActionDispatch::Request] 利用者のリクエスト。ファイルアクセス履歴の接続元になる
    def authorize!(query:, token:, user:, origin:)
      request = lookup(token)
      request.with_lock do
        job = query.find_job(request.ai_audio_job_id)
        raise Invalid unless request.user_id == user.id && request.expires_at.future? && request.authorized_at.nil? && query.source_verified?(job)
        request.update!(authorized_at: Time.current, authorized_ip_address: origin.remote_ip,
          authorized_user_agent: origin.user_agent.to_s, authorized_request_id: origin.request_id.to_s)
      end
    end

    # 生成側に音声の場所と範囲を渡す。1回だけ引き取れる。
    #
    # 履歴の保存と引き取りは同じトランザクションで確定し、履歴の無い配信も、1回の配信に対する二重の履歴も起こさない。
    # 通常のダウンロードと同じく、配信を許すときに残すので、その後の生成の失敗や通信の中断は履歴から区別できない。
    #
    # @raise [Invalid] 期限切れ、権限の喪失、元の音声の変更など
    # @raise [AuditFailed] 履歴を保存できなかった。引き取りも取り消す
    def claim!(token)
      request = lookup(token)
      request.with_lock do
        job = request.ai_audio_job
        source = job.source
        organization = job.organization
        # 接続元の無い行は、この列ができる前の Rails が許可したもの。履歴に残せないので、取り直してもらう。
        raise Invalid unless request.authorized_at && request.authorized_ip_address && request.expires_at.future? && source.organization_id == organization.id &&
          DriveItems::Query.new(organization: organization).find_deliverable(source.id) &&
          AccessPolicy.new(user: request.user, organization: organization).exportable? &&
          TranscriptQuery.new(organization: organization, source: source).source_verified?(job)

        path = AudioSource.source_path!(source)
        result = { source_path: path, ranges: request.ranges, selected_count: request.selected_count,
          source_duration_ms: job.source_duration_ms, filename: source.name, job_id: job.id, gain_db: request.gain_db,
          channel_output: request.channel_output, channel_use: request.channel_use }
        record_access!(request, job, source, organization)
        request.destroy!
        result
      end
    end

    def record_access!(request, job, source, organization)
      origin = Origin.new(remote_ip: request.authorized_ip_address, user_agent: request.authorized_user_agent, request_id: request.authorized_request_id)
      result = DriveItemAccessLogs::Recorder.new(organization: organization, user: request.user, drive_item: source, action: ACCESS_LOG_ACTION,
        request: origin, metadata: { client_type: "web", audio_job_id: job.id, selected_count: request.selected_count,
          range_count: request.ranges.size, duration_ms: request.ranges.sum { |start_ms, end_ms| end_ms - start_ms } }).call
      raise AuditFailed, result.error_message unless result.success?
    end

    def lookup(token)
      raise Invalid unless token.is_a?(String) && token.match?(/\A[0-9a-f]{64}\z/)
      AiAudioExportRequest.find_by!(token_digest: digest(token))
    end

    def digest(token)
      Digest::SHA256.hexdigest(token)
    end
  end
end
