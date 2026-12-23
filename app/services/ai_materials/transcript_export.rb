module AiMaterials
  module TranscriptExport
    class Invalid < StandardError; end
    # 素材区間は数百件になりうる（最大 5 時間の録音）。既定ではその全部を選んでダウンロードする。
    MAX_SELECTION = 5000
    # 再生画面の「音量を自動調整」の倍率（dB、0 は元の音量）。音声全体の最大振幅から求めた 1 つの値。
    MAX_GAIN_DB = 30
    MAX_DURATION_MS = 12.hours.in_milliseconds.to_i
    MAX_PADDING_MS = 30_000
    TTL = 5.minutes
    module_function

    def issue!(query:, job:, user:, ids:, before_ms:, after_ms:, selection: "spans", gain_db: 0)
      raise Invalid unless ids.is_a?(Array) && ids.size.between?(1, MAX_SELECTION) && ids.all? { |id| id.is_a?(Integer) && id.positive? } && ids.uniq == ids
      raise Invalid unless [ before_ms, after_ms ].all? { |ms| ms.is_a?(Integer) && ms.between?(0, MAX_PADDING_MS) }
      raise Invalid unless gain_db.is_a?(Numeric) && gain_db.finite? && gain_db.between?(-MAX_GAIN_DB, MAX_GAIN_DB)
      raise Invalid unless query.source_verified?(job)

      groups = case selection
      when "materials" then query.selected_materials(job, ids)
      when "sentences" then query.selected_sentences(job, ids)
      when "spans" then query.groups(job, query.leaders(job).where(id: ids).to_a)
      else raise Invalid
      end
      raise Invalid unless groups.size == ids.size
      raise Invalid unless groups.all? { |group| group[:downloadable] }
      duration = job.source_duration_ms
      ranges = TranscriptWords.merge_ranges(groups.flat_map { |group| group[:source_ranges] }.map do |start_ms, end_ms|
        [ [ 0, start_ms - before_ms ].max, [ duration, end_ms + after_ms ].min ]
      end)
      total = ranges.sum { |start_ms, end_ms| end_ms - start_ms }
      raise Invalid unless ranges.size.between?(1, MAX_SELECTION) && total.between?(1, MAX_DURATION_MS) && ranges.all? { |start_ms, end_ms| end_ms > start_ms }

      token = SecureRandom.hex(32)
      AiAudioExportRequest.where(expires_at: ..Time.current).delete_all
      AiAudioExportRequest.create!(ai_audio_job: job, user: user, token_digest: digest(token), ranges: ranges,
        selected_count: ids.size, gain_db: gain_db.to_f.round(3), expires_at: TTL.from_now)
      { token: token, duration_ms: total }
    end

    def authorize!(query:, token:, user:)
      request = lookup(token)
      request.with_lock do
        job = query.find_job(request.ai_audio_job_id)
        raise Invalid unless request.user_id == user.id && request.expires_at.future? && request.authorized_at.nil? && query.source_verified?(job)
        request.update!(authorized_at: Time.current)
      end
    end

    def claim!(token)
      request = lookup(token)
      request.with_lock do
        job = request.ai_audio_job
        source = job.source
        organization = job.organization
        raise Invalid unless request.authorized_at && request.expires_at.future? && source.organization_id == organization.id &&
          DriveItems::Query.new(organization: organization).find_deliverable(source.id) &&
          AccessPolicy.new(user: request.user, organization: organization).enabled? &&
          TranscriptQuery.new(organization: organization, source: source).source_verified?(job)

        path = AudioSource.source_path!(source)
        result = { source_path: path, ranges: request.ranges, selected_count: request.selected_count,
          source_duration_ms: job.source_duration_ms, filename: source.name, job_id: job.id, gain_db: request.gain_db }
        request.destroy!
        result
      end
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
