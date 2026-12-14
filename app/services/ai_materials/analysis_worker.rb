module AiMaterials
  class AnalysisWorker
    class InvalidLease < StandardError; end
    class InvalidResult < StandardError; end
    class Unavailable < StandardError; end
    class InvalidTranscript < Unavailable; end

    USAGE_REJECTIONS = %w[
      usage_limit development_limit provider_limit gateway_monthly_cost gateway_daily_gemini_calls
      gateway_duplicate_request gateway_concurrency gateway_rate gateway_daily_audio
    ].freeze

    FAILURE_CODES = {
      "mitsubachi" => %w[prepare_failed save_failed],
      "gateway" => %w[usage_limit development_limit gateway_http_error connection_failed invalid_response
                      gateway_monthly_cost gateway_daily_gemini_calls gateway_duplicate_request gateway_concurrency gateway_rate gateway_daily_audio
                      development_settings_unavailable invalid_development_signature gateway_authentication_failed
                      gateway_settings_unavailable meter_unavailable inference_paused],
      "gemini" => %w[provider_limit provider_error provider_invalid_request invalid_provider_response provider_safety_block provider_timeout],
      "workers_ai" => %w[provider_limit provider_error provider_invalid_request invalid_provider_response]
    }.freeze

    def claim
      expire_stale!
      10.times do
        result = AiAudioAnalysis.transaction do
          analysis = ready_analyses.order(:id).lock("FOR UPDATE SKIP LOCKED").first
          next :empty unless analysis

          operation = analysis.operation
          begin
            item = authorized_source!(analysis, operation)
            attributes = if operation == "transcription"
              segment = analysis.ai_audio_segment
              { source_path: AudioSource.path!(item), duration_ms: segment.end_ms - segment.start_ms }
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
            lease_expires_at: SegmentAnalyses::LEASE.from_now)
          AnalysisLog.record(analysis, "claimed", operation)
          { id: analysis.id, operation: operation, lease_token: analysis.lease_token, **attributes }
        end
        return if result == :empty
        return result if result
      end
      nil
    end

    def permit(id:, token:)
      result = with_lease(id, token) do |analysis, operation|
        authorized_source!(analysis, operation)
        usage = reserved_usage(analysis, operation) || raise(Unavailable)
        UsageBudget.new.admit!(usage)
      rescue UsageBudget::Limit => error
        AnalysisLog.record(analysis, "usage_rejected", operation, reason: "analysis_limit", **error.details)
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
        renamed = operation == "summary" && SegmentFilename.apply(item, analysis.ai_audio_segment, fields[:summary][:filename_title])
        analysis.update!(fields.merge(analysis.state_column(operation) => "succeeded", error_code: nil,
          lease_token: nil, lease_expires_at: nil, (operation == "summary" ? :summarized_at : :transcribed_at) => Time.current))
        usage.update!(state: "consumed")
        AnalysisLog.record(analysis, "completed", operation, reservation_id: usage.id, model: usage.model,
          audio_ms: usage.audio_ms, request_count: usage.request_count, gateway_request_ids: gateway_request_ids(result),
          filename_changed: renamed, **provider_post_metadata(result))
        SegmentAnalyses.new.enqueue_requested_summary!(analysis) if operation == "transcription"
      end
    end

    def fail(id:, token:, dispatched:, failure: nil)
      with_lease(id, token) do |analysis, operation|
        finish_failure!(analysis, operation, "analysis_failed", dispatched == false ? "released" : "unknown",
          **failure_metadata(failure), **provider_post_metadata(failure))
      end
    end

    private

    def failure_metadata(failure)
      return {} unless failure.is_a?(Hash)

      source, code = failure.values_at("failure_source", "failure_code")
      return {} unless FAILURE_CODES.fetch(source, []).include?(code)

      details = { failure_source: source, failure_code: code }
      %w[provider_status gateway_status].each do |key|
        value = failure[key]
        details[key.to_sym] = value if value.is_a?(Integer) && value.between?(300, 599)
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

        post.slice("destination", "sent_at", "gateway_request_id", "provider_request_id", "status", "body")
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
      unless text.is_a?(String) && text.length <= SegmentAnalyses::MAX_TEXT &&
          (language.nil? || (language.is_a?(String) && language.length <= 32)) &&
          [ UsageBudget::TRANSCRIPTION_MODEL, "mock" ].include?(model) &&
          duration.is_a?(Integer) && duration.between?(1, usage.audio_ms) &&
          requests.is_a?(Integer) && requests.between?(1, usage.request_count)
        raise InvalidResult
      end
      usage.update!(audio_ms: duration, request_count: requests,
        estimated_neurons: UsageBudget.neurons(duration), estimated_cost_micro_usd: UsageBudget.cloud_cost(duration) + requests)
      segments = TranscriptionSegments.validate!(result["segments"], segment.end_ms - segment.start_ms)
      { transcription: text, transcription_model: model, language: language, transcription_segments: segments,
        summary_state: "idle", summary: nil, summary_model: nil }
    rescue TranscriptionSegments::Invalid
      raise InvalidResult
    end

    def validate_summary!(result, usage)
      text, category, keywords, entities, model = result.values_at("summary", "category", "keywords", "entities", "model")
      correction, status, version, cost = result.values_at("corrected_transcription", "correction_status", "railway_data_version", "estimated_cost_micro_usd")
      unless text.is_a?(String) && text.length.between?(1, 4_000) &&
          category.is_a?(String) && category.length <= 120 &&
          [ keywords, entities ].all? { |items| items.is_a?(Array) && items.length <= 30 && items.all? { |item| item.is_a?(String) && item.length <= 120 } } &&
          [ UsageBudget::SUMMARY_MODEL, "mock" ].include?(model) &&
          [ nil, "applied", "not_applied", "non_transit" ].include?(status) &&
          (status == "applied" ? correction.is_a?(String) && correction.present? && correction.length <= 18_000 : correction.nil?) &&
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
      ready_analyses(include_ended: true).where(updated_at: ...30.minutes.ago).limit(50).each do |analysis|
        analysis.with_lock do
          operation = analysis.operation
          next unless analysis.public_send(analysis.state_column(operation)) == "queued" && analysis.updated_at < 30.minutes.ago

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

    def reserved_usage(analysis, operation)
      analysis.ai_audio_analysis_usages.find_by(operation: operation, state: "reserved")
    end

    def finish_failure!(analysis, operation, error_code, usage_state, **metadata)
      reserved_usage(analysis, operation)&.update!(state: usage_state)
      analysis.update!(analysis.state_column(operation) => "failed", error_code: error_code,
        lease_token: nil, lease_expires_at: nil)
      event = USAGE_REJECTIONS.include?(metadata[:failure_code]) ? "usage_rejected" : "failed"
      AnalysisLog.record(analysis, event, operation, reason: error_code, usage_state: usage_state, **metadata)
    end
  end
end
