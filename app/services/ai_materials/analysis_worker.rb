module AiMaterials
  class AnalysisWorker
    class InvalidLease < StandardError; end
    class InvalidResult < StandardError; end
    class Unavailable < StandardError; end
    class InvalidTranscript < Unavailable; end

    # Provider quota refusals: the Gateway's ledger before inference, or the
    # provider naming a used-up quota. The worker reports when it recovers.
    QUOTA_CODES = %w[
      quota_rpm quota_tpm quota_rpd quota_tpd quota_neurons_per_day quota_concurrency quota_provider
    ].freeze

    USAGE_REJECTIONS = (%w[
      usage_limit development_limit provider_limit gateway_monthly_cost gateway_daily_gemini_calls
      gateway_duplicate_request gateway_concurrency gateway_rate gateway_daily_audio
      provider_quota_exhausted provider_quota_disabled quota_not_configured quota_request_too_large
    ] + QUOTA_CODES).freeze

    # Codes of older Gateways stay readable for analyses that failed before.
    FAILURE_CODES = {
      "mitsubachi" => %w[prepare_failed save_failed analysis_limit],
      "gateway" => %w[usage_limit development_limit gateway_http_error connection_failed invalid_response
                      gateway_monthly_cost gateway_daily_gemini_calls gateway_duplicate_request gateway_concurrency gateway_rate gateway_daily_audio
                      development_settings_unavailable invalid_development_signature gateway_authentication_failed
                      gateway_settings_unavailable meter_unavailable inference_paused
                      quota_not_configured quota_request_too_large] + QUOTA_CODES,
      "gemini" => %w[provider_limit provider_error provider_invalid_request invalid_provider_response provider_safety_block provider_timeout
                     provider_unreachable provider_quota_exhausted provider_quota_disabled provider_invalid_json
                     provider_invalid_review_items provider_output_truncated quota_unavailable],
      "workers_ai" => %w[provider_limit provider_error provider_invalid_request invalid_provider_response provider_timeout]
    }.freeze

    MODEL_NAME = /\A[a-z0-9][a-z0-9._-]{0,99}\z/

    # Who stopped the work, as the worker and the Gateway report it. Kept apart
    # from the HTTP statuses and the failure code.
    FAILURE_CLASSES = %w[provider_error provider_quota network provider_contract provider_rejected
                         rejected apply_failed stale stalled timeout prerequisite internal].freeze

    # A model name the Gateway reported, or nil.
    def self.model_name(value)
      value if value.is_a?(String) && value.match?(MODEL_NAME)
    end

    # Waits the worker may report. Older Gateways refused with their own codes.
    WAITABLE_CODES = {
      "gateway" => QUOTA_CODES + %w[usage_limit gateway_monthly_cost gateway_daily_gemini_calls gateway_concurrency gateway_rate gateway_daily_audio],
      "gemini" => %w[provider_quota_exhausted],
      # The organization's own allocation, which recovers when its period ends.
      "mitsubachi" => %w[analysis_limit]
    }.freeze

    # A Gemini day lasts at most 25 hours. Later recovery times are capped.
    MAXIMUM_QUOTA_WAIT = 26.hours
    # A monthly allocation recovers at most a month later.
    MAXIMUM_ALLOCATION_WAIT = 32.days

    def claim
      expire_stale!
      10.times do
        result = AiAudioAnalysis.transaction do
          analysis = ready_analyses.where("ai_audio_analyses.available_at IS NULL OR ai_audio_analyses.available_at <= ?", Time.current)
            .order(:id).lock("FOR UPDATE SKIP LOCKED").first
          next :empty unless analysis

          operation = analysis.operation
          begin
            item = authorized_source!(analysis, operation)
            attributes = if operation == "transcription"
              segment = analysis.ai_audio_segment
              # 命名のみの区間は元ファイルの範囲。Go はその範囲だけを読む（分割した素材は 0 から全体）。
              # AI認識用の範囲（区間の先頭から）があれば、Go はその部分だけを連結して送り、時刻は区間に戻す。
              # 利用枠待ちの前に答えを得た要求の分は、送り直さずに続きから（partial_result）。
              { source_path: AudioSource.segment_audio_path!(segment, item), duration_ms: segment.end_ms - segment.start_ms,
                source_start_ms: segment.item_start_ms, recognition_ranges: segment.recognition_ranges.presence,
                audio_speed: segment.ai_audio_job.audio_speed, source_is_original: segment.ai_audio_job.naming_only?,
                partial_result: partial_result(analysis) }.compact
            else
              { transcription: analysis.transcription, segments: analysis.transcription_segments }
            end
          rescue InvalidTranscript
            finish_failure!(analysis, operation, "invalid_transcript", "released")
            next
          rescue Unavailable, AudioSource::Unsupported, AudioSource::TooLarge, ActiveRecord::RecordNotFound
            finish_failure!(analysis, operation, "source_unavailable", "released")
            next
          end
          analysis.update!(analysis.state_column(operation) => "running", lease_token: SecureRandom.uuid,
            lease_expires_at: SegmentAnalyses::LEASE.from_now, available_at: nil, error_code: nil)
          AnalysisLog.record(analysis, "claimed", operation)
          { id: analysis.id, operation: operation, lease_token: analysis.lease_token, **attributes }
        end
        return if result == :empty
        return result if result
      end
      nil
    end

    # Work that waited for the organization's allocation has no reservation
    # yet; it is reserved here. A refusal that recovers is answered with its
    # recovery time, and the worker reports the wait (#fail).
    def permit(id:, token:)
      result = with_lease(id, token) do |analysis, operation|
        authorized_source!(analysis, operation)
        usage = reserved_usage(analysis, operation) || UsageBudget.new.reserve!(analysis, operation)
        UsageBudget.new.admit!(usage)
      rescue UsageBudget::Limit => error
        AnalysisLog.record(analysis, "usage_rejected", operation, reason: "analysis_limit", **error.details) unless error.recoverable?
        error
      end
      raise result if result.is_a?(UsageBudget::Limit)
    end

    def complete(id:, token:, result:)
      with_lease(id, token) do |analysis, operation|
        item = authorized_source!(analysis, operation, lock: operation == "summary")
        usage = reserved_usage(analysis, operation) || raise(InvalidLease)
        fields = if operation == "transcription"
          validate_transcription!(result, usage, analysis.ai_audio_segment)
        else
          validate_summary!(result, usage)
        end
        # 個別の補正は1回の推論で終わり、文章生成モデルだけの結果を別に持たない。文字起こしのやり直しでも古い結果を残さない。
        fields[:text_model_transcription] = nil
        renamed = operation == "summary" && SegmentFilename.apply(item, analysis.ai_audio_segment, fields[:summary][:filename_title])
        analysis.update!(fields.merge(analysis.state_column(operation) => "succeeded", error_code: nil, retained_response: nil,
          lease_token: nil, lease_expires_at: nil, (operation == "summary" ? :summarized_at : :transcribed_at) => Time.current))
        if operation == "transcription"
          TranscriptWords.store_material!(analysis)
        else
          TranscriptCorrections.correct!(analysis, fields[:summary][:corrected_transcription])
        end
        TranscriptSentences.rebuild!(analysis.ai_audio_segment.ai_audio_job)
        # The reservation names the model planned; the result names the one
        # the Gateway used from its pool, which is what is kept.
        model = fields[(operation == "summary" ? :summary_model : :transcription_model)]
        usage.update!(state: "consumed", model: model)
        # 文字起こしは区間・AI認識用の範囲の長さと、実際に送った長さ・処理時間も残す。
        lengths = operation == "transcription" ? AudioMetrics.segment(analysis.ai_audio_segment).merge(AudioMetrics.sent(result)) : {}
        AnalysisLog.record(analysis, "completed", operation, reservation_id: usage.id, model: model,
          audio_ms: usage.audio_ms, request_count: usage.request_count, gateway_request_ids: gateway_request_ids(result),
          filename_changed: renamed, **lengths, **PlaybackMetrics.from(result), **provider_post_metadata(result))
        if operation == "transcription"
          SegmentAnalyses.new.enqueue_requested_summary!(analysis)
          AudioMetrics.transcription_finished!(analysis.ai_audio_segment.ai_audio_job)
        end
      end
    end

    def fail(id:, token:, dispatched:, failure: nil)
      with_lease(id, token) do |analysis, operation|
        retain!(analysis, operation, failure)
        if (retry_at = quota_retry_at(failure))
          defer_for_quota!(analysis, operation, retry_at, allocation: failure["failure_source"] == "mitsubachi",
            **failure_metadata(failure), **PlaybackMetrics.from(failure), **provider_post_metadata(failure))
        else
          sent = operation == "transcription" ? AudioMetrics.sent(failure).slice(:sent_audio_ms) : {}
          finish_failure!(analysis, operation, "analysis_failed", dispatched == false ? "released" : "unknown",
            **failure_metadata(failure), **sent, **PlaybackMetrics.from(failure), **provider_post_metadata(failure))
          AudioMetrics.transcription_finished!(analysis.ai_audio_segment.ai_audio_job) if operation == "transcription"
        end
      end
    end

    private

    # What the provider answered before the work failed is kept, never asked
    # for again: an answer that could not be used (provider_response), a
    # result Ruby refused to save, or the requests answered before a quota
    # wait (a partial transcription, resumed from there).
    def retain!(analysis, operation, failure)
      return unless failure.is_a?(Hash)

      answer, result = failure.values_at("provider_response", "result")
      answer = nil unless answer.is_a?(String)
      result = nil unless result.is_a?(Hash)
      return unless answer || result

      # 送信本文と応答は監査イベントに残る。同じものを解析の行に重ねて持たない。
      result = result&.except("provider_posts")
      partial = operation == "transcription" && failure["quota_wait"] == true && result &&
        result["chunks"].is_a?(Integer) && result["chunks_done"].is_a?(Integer) && result["chunks_done"].between?(1, result["chunks"] - 1)
      analysis.update!(retained_response: { "operation" => operation, "failure_code" => failure["failure_code"].to_s.first(64),
        "provider_response" => answer, "result" => result, "partial" => partial || nil, "recorded_at" => Time.current.iso8601 }.compact)
    end

    def partial_result(analysis)
      retained = analysis.retained_response
      return unless retained.is_a?(Hash) && retained["operation"] == "transcription" && retained["partial"] == true

      retained["result"]
    end

    # The worker marks a quota wait and names the recovery time. The analysis
    # is not failed: it stays queued with its reservation until then.
    def quota_retry_at(failure)
      return unless failure.is_a?(Hash) && failure["quota_wait"] == true

      source, code = failure.values_at("failure_source", "failure_code")
      return unless WAITABLE_CODES.fetch(source, []).include?(code)

      now = Time.current
      retry_at = Time.iso8601(failure["retry_at"].to_s) rescue nil
      maximum = source == "mitsubachi" ? MAXIMUM_ALLOCATION_WAIT : MAXIMUM_QUOTA_WAIT
      (retry_at || now + 1.minute).clamp(now + 1.second, now + maximum)
    end

    # allocation はテナントの利用枠（組織の上限）による待機。ポリシーを緩めたときに再評価する。
    def defer_for_quota!(analysis, operation, retry_at, allocation:, **metadata)
      analysis.update!(analysis.state_column(operation) => "queued", error_code: "quota_waiting",
        lease_token: nil, lease_expires_at: nil, available_at: retry_at, allocation_wait: allocation)
      AnalysisLog.record(analysis, "quota_waiting", operation, reason: "quota_waiting",
        retry_at: retry_at.utc.iso8601, retry_after_seconds: (retry_at - Time.current).ceil, **metadata)
    end

    def failure_metadata(failure)
      return {} unless failure.is_a?(Hash)

      source, code = failure.values_at("failure_source", "failure_code")
      return {} unless FAILURE_CODES.fetch(source, []).include?(code)

      details = { failure_source: source, failure_code: code }
      details[:failure_class] = failure["failure_class"] if FAILURE_CLASSES.include?(failure["failure_class"])
      details[:model] = failure["model"] if failure["model"].is_a?(String) && failure["model"].match?(MODEL_NAME)
      reason = failure["provider_block_reason"]
      details[:provider_block_reason] = reason if reason.is_a?(String) && reason.match?(/\A[A-Z_]{1,64}\z/)
      %w[provider_status gateway_status].each do |key|
        value = failure[key]
        # A provider that answered HTTP 200 with something unreadable keeps its 200.
        details[key.to_sym] = value if value.is_a?(Integer) && value.between?(200, 599)
      end
      id = failure["gateway_request_id"]
      details[:gateway_request_id] = id if id.is_a?(String) && id.match?(/\A[0-9a-f-]{36}\z/i)
      if source == "gateway" && code == "development_limit"
        maximum, used = failure.values_at("limit_maximum", "limit_used")
        if maximum.is_a?(Integer) && maximum >= 0 && used.is_a?(Integer) && used >= maximum
          details.merge!(limit_scope: "system", limit_period: "process", limit_unit: "request_count",
            limit_maximum: maximum, limit_used: used, limit_requested: 1)
        end
      end
      details
    end

    def provider_post_metadata(payload)
      return {} unless payload.is_a?(Hash)

      posts = Array(payload["provider_posts"]).first(8).filter_map do |post|
        next unless post.is_a?(Hash) && post["destination"].is_a?(String) &&
          post["destination"].match?(%r{\Ahttps://generativelanguage\.googleapis\.com/v1beta/models/[\w.-]+:generateContent\z}) &&
          post["body"].is_a?(Hash)

        post.slice("destination", "sent_at", "gateway_request_id", "provider_request_id", "status", "body",
          "responded_at", "response", "response_omitted", "verdict", "failure_code", "validation", "provider_state", "provider_state_absent",
          "input_tokens", "output_tokens")
      end
      posts.empty? ? {} : { provider_posts: posts }
    end

    def gateway_request_ids(result)
      ids = result["gateway_request_ids"]
      ids = [ result["gateway_request_id"] ] unless ids.is_a?(Array)
      ids.first(200).select { |id| id.is_a?(String) && id.match?(/\A[0-9a-f-]{36}\z/i) }
    end

    def validate_transcription!(result, usage, segment)
      text, language, model, duration, requests = result.values_at("transcription", "language", "model", "audio_ms", "request_count")
      unless text.is_a?(String) &&
          (language.nil? || (language.is_a?(String) && language.length <= 32)) &&
          [ UsageBudget::TRANSCRIPTION_MODEL, "mock" ].include?(model) &&
          duration.is_a?(Integer) && duration.between?(1, usage.audio_ms) &&
          requests.is_a?(Integer) && requests.between?(1, usage.request_count)
        raise InvalidResult
      end
      usage.update!(UsageMeasure.whisper_settled(duration, requests))
      segments = TranscriptionSegments.validate!(result["segments"], segment.end_ms - segment.start_ms)
      { transcription: text, transcription_model: model, language: language, transcription_segments: segments,
        summary_state: "idle", summary: nil, summary_model: nil }
    rescue TranscriptionSegments::Invalid
      raise InvalidResult
    end

    def validate_summary!(result, usage)
      text, category, keywords, entities, model = result.values_at("summary", "category", "keywords", "entities", "model")
      correction, status, version, cost = result.values_at("corrected_transcription", "correction_status", "railway_data_version", "estimated_cost_micro_usd")
      # What the provider answered is stored as it is: only the types are
      # checked, not lengths or counts. The model is the one the Gateway
      # used from its pool.
      unless text.is_a?(String) && text.present? && category.is_a?(String) &&
          [ keywords, entities ].all? { |items| items.is_a?(Array) && items.all?(String) } &&
          model.is_a?(String) && model.match?(MODEL_NAME) &&
          [ nil, "applied", "not_applied", "non_transit" ].include?(status) &&
          (status == "applied" ? correction.is_a?(String) && correction.present? : correction.nil?) &&
          (version.nil? || version.is_a?(String) && version.match?(/\A[0-9a-f]{64}\z/)) &&
          (cost.nil? || cost.is_a?(Integer) && cost.between?(0, usage.estimated_cost_micro_usd))
        raise InvalidResult
      end
      usage.update!(estimated_cost_micro_usd: cost) unless cost.nil?
      { summary: { summary: text, category: category, keywords: keywords, entities: entities,
        filename_title: SegmentFilename.clean(result["filename_title"]), corrected_transcription: correction,
        correction_status: status, railway_data_version: version }, summary_model: model }
    end

    def with_lease(id, token)
      analysis = AiAudioAnalysis.find(id)
      analysis.with_lock do
        operation = analysis.operation
        unless analysis.public_send(analysis.state_column(operation)) == "running" &&
            analysis.lease_expires_at&.future? && analysis.lease_token.present? &&
            ActiveSupport::SecurityUtils.secure_compare(analysis.lease_token, token.to_s)
          raise InvalidLease
        end

        yield analysis, operation
      end
    end

    def authorized_source!(analysis, operation, lock: false)
      raise InvalidTranscript if operation == "summary" && analysis.invalid_browser_transcript?

      segment = analysis.ai_audio_segment
      job = segment.ai_audio_job
      raise Unavailable unless ProcessingOptions.permits?(job, operation)
      membership = job.organization_membership
      unless membership.organization_id == job.organization_id && AnalysisAccess.allowed?(membership, operation)
        raise Unavailable
      end
      items = job.organization.drive_items.active
      source = (lock ? items.lock : items).find(segment.drive_item_id)
      raise Unavailable unless source.file_hash == analysis.source_sha256

      source
    end

    def expire_stale!
      now = Time.current
      AiAudioAnalysis.where(lease_expires_at: ...now).limit(50).each do |analysis|
        analysis.with_lock do
          next unless analysis.lease_expires_at && analysis.lease_expires_at <= now

          finish_failure!(analysis, analysis.operation, "analysis_timeout", "unknown")
        end
      end
      # A queue timeout counts from the time an analysis became claimable, so
      # a quota wait, however long, does not end it.
      ready_analyses(include_ended: true)
        .where("GREATEST(ai_audio_analyses.updated_at, COALESCE(ai_audio_analyses.available_at, ai_audio_analyses.updated_at)) < ?", 30.minutes.ago)
        .limit(50).each do |analysis|
        analysis.with_lock do
          operation = analysis.operation
          claimable_since = [ analysis.updated_at, analysis.available_at ].compact.max
          next unless analysis.public_send(analysis.state_column(operation)) == "queued" && claimable_since < 30.minutes.ago

          finish_failure!(analysis, operation, "queue_timeout", "released")
        end
      end
    end

    def ready_analyses(include_ended: false)
      waiting = AiAudioAnalysis.where(transcription_state: "queued").or(AiAudioAnalysis.where(summary_state: "queued"))
      waiting = waiting.where(<<~SQL)
        ai_audio_analyses.transcription_state = 'queued' OR NOT EXISTS (
          SELECT 1 FROM ai_audio_segments AS segment
          JOIN ai_audio_jobs AS job ON job.id = segment.ai_audio_job_id
          WHERE segment.id = ai_audio_analyses.ai_audio_segment_id
            AND job.processing_options->>'collection_pipeline' = 'two_stage'
        )
      SQL
      waiting = waiting.where(<<~SQL)
        ai_audio_analyses.transcription_state <> 'queued' OR NOT EXISTS (
          SELECT 1 FROM ai_audio_segments AS segment
          JOIN ai_audio_jobs AS job ON job.id = segment.ai_audio_job_id
          WHERE segment.id = ai_audio_analyses.ai_audio_segment_id
            AND job.cloud_transcription_provider = 'gemini_transcribe'
            AND job.processing_options->>'transcription' = 'cloud'
        )
      SQL
      return waiting unless BrowserRun.available?

      ended = include_ended ? "" : "OR run.state = 'ended'"
      waiting.where(<<~SQL)
        NOT EXISTS (
          SELECT 1 FROM ai_audio_segments AS segment
          JOIN ai_browser_audio_runs AS run ON run.audio_job_id = segment.ai_audio_job_id
          WHERE segment.id = ai_audio_analyses.ai_audio_segment_id
          AND (run.state = 'interrupted' OR (run.state = 'active' AND run.expires_at <= now()) #{ended})
        )
      SQL
    end

    # 提供元か Gateway が失敗したと分かっているときは、その後に元音声が消えていても失敗の原因はシステム側にある。
    def withdrawn_after_dispatch?(analysis, usage_state, failure_source)
      return false unless usage_state == "unknown" && %w[gemini workers_ai gateway].exclude?(failure_source)

      segment = analysis.ai_audio_segment
      AudioSource.withdrawn?(segment.ai_audio_job.organization, segment.drive_item_id, analysis.source_sha256)
    end

    def reserved_usage(analysis, operation)
      analysis.ai_audio_analysis_usages.find_by(operation: operation, state: "reserved")
    end

    def finish_failure!(analysis, operation, error_code, usage_state, **metadata)
      usage = reserved_usage(analysis, operation)
      # unknown は送信の実績として残し、テナントの利用量には数えない（AiAudioAnalysisUsage.counted）。
      refund = usage&.refund_on_failure && !withdrawn_after_dispatch?(analysis, usage_state, metadata[:failure_source])
      usage&.update!(state: usage_state, refund_on_failure: refund)
      analysis.update!(analysis.state_column(operation) => "failed", error_code: error_code,
        lease_token: nil, lease_expires_at: nil)
      event = USAGE_REJECTIONS.include?(metadata[:failure_code]) ? "usage_rejected" : "failed"
      AnalysisLog.record(analysis, event, operation, reason: error_code, usage_state: usage_state, **metadata)
    end
  end
end
