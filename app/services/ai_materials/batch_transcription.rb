module AiMaterials
  class BatchTranscription
    MODEL = "gemini-transcribe-1"
    # The Go worker decides whether a failure is retried and when. This ceiling
    # matches its limit and also stops batches whose worker never reports back.
    MAX_ATTEMPTS = 3
    MAX_PART_TEXT = 96_000
    LEASE = 15.minutes
    # A worker may send several ready batches of one member as one request.
    # Each batch keeps its own lease, attempts, result and audit trail; only
    # the provider call is shared. New batches wait this long for companions.
    DISPATCH_WINDOW_MS = 3_000
    DISPATCH_MAX_BATCHES = 20
    DISPATCH_POLICIES = %w[fair fifo].freeze
    DISPATCH_CANDIDATES = 100

    class Unavailable < StandardError; end
    class InvalidResult < StandardError; end

    def enqueue!(job, segments)
      return if segments.empty?

      maximum = Integer(ENV.fetch("MITSUBACHI_GEMINI_TRANSCRIBE_BATCH_MS", TranscriptionBatchPlan::MAXIMUM_MS.to_s), exception: false)
      raise WorkerJobs::NotAuthorized unless maximum&.between?(1_000, TranscriptionBatchPlan::MAXIMUM_MS)

      segments.each do |segment|
        segment.create_ai_audio_analysis!(source_sha256: segment.drive_item.file_hash,
          transcription_state: "queued", transcription_method: "cloud", correction_requested: job.processing_options.fetch("gemini"))
      end
      TranscriptionBatchPlan.build(segments, maximum_ms: maximum).each_with_index do |plan, index|
        job.ai_audio_transcription_batches.create!(**plan, position: index + 1, available_at: Time.current)
      end
    end

    def claim
      10.times do
        data = AiAudioTranscriptionBatch.transaction do
          now = Time.current
          batch = ready_batches(now).order(:available_at, :id).lock("FOR UPDATE SKIP LOCKED").first
          next :empty unless batch

          lease!(batch, now)&.tap { audit(batch, "claimed") }
        end
        return if data == :empty
        return data if data
      end
      nil
    end

    # Leases the next batch and every ready batch of the same member that fits
    # beside it in one provider request. The worker sends them together and
    # reports each batch separately. Batches of different organizations or
    # members are never grouped, so one request only holds audio its owner
    # could already read.
    def claim_group
      maximum = maximum_ms
      10.times do
        group = AiAudioTranscriptionBatch.transaction do
          now = Time.current
          lead = next_lead(now, maximum)
          next :empty unless lead

          lead_data = lease!(lead, now)
          next unless lead_data

          leased = [ [ lead, lead_data ] ]
          total = lead.duration_ms
          companions(lead, now).each do |batch|
            break if leased.size >= dispatch_max_batches
            next if total + TranscriptionBatchPlan::PADDING_MS + batch.duration_ms > maximum

            data = lease!(batch, now)
            next unless data

            leased << [ batch, data ]
            total += TranscriptionBatchPlan::PADDING_MS + batch.duration_ms
          end
          dispatch_id = SecureRandom.uuid
          leased.each do |batch, _|
            audit(batch, "claimed", dispatch_id: dispatch_id, dispatch_size: leased.size, dispatch_audio_ms: total)
          end
          { dispatch_id: dispatch_id, batches: leased.map(&:last) }
        end
        return if group == :empty
        return group if group
      end
      nil
    end

    def permit(id, token)
      with_lease(id, token) do |batch|
        inputs_for(batch)
        analyses_for(batch).sort_by(&:id).each do |analysis|
          analysis.with_lock do
            usages = analysis.ai_audio_analysis_usages.where(operation: "transcription", model: MODEL)
            next if usages.where(state: "consumed").exists?

            usage = usages.find_by(state: "reserved") || UsageBudget.new.reserve!(analysis, "transcription")
            UsageBudget.new.admit!(usage)
          end
        end
      end
    end

    def complete(id, token, payload)
      with_lease(id, token, lock_job: true, allow_completed: true) do |batch|
        inputs_for(batch)
        results = validate_results!(batch, payload["parts"])
        batch.update!(state: "completed", results: results, lease_token: nil, lease_expires_at: nil)
        related = batch.ai_audio_job.ai_audio_transcription_batches.order(:position).to_a
        analyses_for(batch).sort_by(&:id).each do |analysis|
          analysis.with_lock { save_segment!(analysis, related) }
        end
        audit(batch, "completed", **metrics(payload))
        # The final transcript now lives on each segment. Keep durable completion
        # markers and mappings without duplicating the text after the job finishes.
        if related.all? { |part| part.state == "completed" }
          batch.ai_audio_job.ai_audio_transcription_batches.update_all(results: nil)
        end
      end
    end

    def fail(id, token, payload)
      with_lease(id, token, lock_job: true) do |batch|
        now = Time.current
        requested_time = payload["retry_at"]
        begin
          requested_time = Time.iso8601(requested_time) if requested_time.is_a?(String)
        rescue ArgumentError
          requested_time = nil
        end
        retry_at = requested_time.is_a?(Time) ? requested_time.clamp(now + 1.second, now + 31.days) : now + 30.seconds
        delay = (retry_at - now).ceil
        code = payload["reason"]
        code = "transcription_failed" unless code.is_a?(String) && code.match?(/\A[a-z0-9_]{1,64}\z/)
        details = metrics(payload).merge(failure_details(payload, code))
        maximum = payload["maximum_audio_ms"]
        if code == "gateway_batch_above_quota" && maximum.is_a?(Integer) && maximum.between?(1_000, batch.duration_ms - 1)
          # The Gateway rejected the size before inference and named the size
          # that fits. This is the only case that changes the batch layout.
          repack!(batch, maximum, now, attempts: batch.attempts - 1)
        elsif payload["quota"] == true
          batch.update!(state: "quota_waiting", available_at: retry_at, lease_token: nil, lease_expires_at: nil,
            attempts: batch.attempts - 1, quota_wait_started_at: now)
          audit(batch, "quota_waiting", reason: code, retry_after_seconds: delay, **details)
        elsif payload["retryable"] == true && requested_time.is_a?(Time) && batch.attempts < MAX_ATTEMPTS
          # The worker sends retry_at only for transient failures it retries.
          batch.update!(state: "queued", available_at: retry_at, lease_token: nil, lease_expires_at: nil)
          audit(batch, "retry_scheduled", reason: code, retry_after_seconds: delay, **details)
        else
          finish_failure!(batch, code, retryable: payload["retryable"] == true, **details)
        end
      end
    end

    def retry(job)
      job.with_lock do
        return false unless eligible?(job)

        failed = job.ai_audio_transcription_batches.where(state: "failed", retryable: true).lock.to_a
        return false if failed.empty?

        failed.each do |batch|
          analyses = analyses_for(batch)
          # A person asked for another run of the same batch, unchanged.
          batch.update!(state: "queued", attempts: 0, available_at: Time.current)
          analyses.each do |analysis|
            analysis.update!(transcription_state: "queued", error_code: nil) if analysis.transcription_state == "failed"
          end
          audit(batch, "retry_requested")
        end
      end
      true
    end

    private

    # Returns the claim payload, or nil when the batch was finished instead.
    def lease!(batch, now)
      if batch.attempts >= MAX_ATTEMPTS
        finish_failure!(batch, "lease_expired", retryable: true)
        return
      end
      begin
        inputs = inputs_for(batch)
      rescue Unavailable, AudioSource::Unsupported, AudioSource::TooLarge, ActiveRecord::RecordNotFound
        finish_failure!(batch, "source_unavailable", retryable: false)
        return
      end

      waited = batch.quota_wait_started_at ? ((now - batch.quota_wait_started_at) * 1000).round : 0
      batch.update!(state: "running", lease_token: SecureRandom.uuid, lease_expires_at: LEASE.from_now,
        attempts: batch.attempts + 1, quota_wait_ms: batch.quota_wait_ms + waited, quota_wait_started_at: nil,
        claimed_at: now)
      { id: batch.id, job_id: batch.ai_audio_job_id, organization_id: batch.ai_audio_job.organization_id,
        lease_token: batch.lease_token, duration_ms: batch.duration_ms, attempt: batch.attempts, parts: inputs }
    end

    # The batch that starts the next request. A new batch waits for the
    # dispatch window so companions arriving shortly after can join it; one
    # that already ran, waited for quota, or leaves no room for another goes
    # at once. The policy decides whose batch goes first.
    def next_lead(now, maximum)
      window = dispatch_window_ms
      settled = ready_batches(now).where(
        "ai_audio_transcription_batches.created_at <= :settled OR ai_audio_transcription_batches.attempts > 0 OR " \
        "ai_audio_transcription_batches.state <> 'queued' OR ai_audio_transcription_batches.duration_ms > :full",
        settled: now - (window / 1000.0).seconds, full: maximum - TranscriptionBatchPlan::PADDING_MS - 1_000
      )
      candidates = settled.order(:available_at, :id).limit(DISPATCH_CANDIDATES)
        .select("ai_audio_transcription_batches.id, ai_audio_transcription_batches.available_at, " \
          "ai_audio_jobs.organization_id AS dispatch_organization_id, " \
          "ai_audio_jobs.organization_membership_id AS dispatch_membership_id").to_a
      dispatch_order(candidates).each do |candidate|
        batch = settled.where(id: candidate.id).lock("FOR UPDATE SKIP LOCKED").first
        return batch if batch
      end
      nil
    end

    # fifo keeps arrival order. fair first serves the organization, then the
    # member, whose previous request started longest ago, so one heavy user
    # cannot hold the queue while others wait.
    def dispatch_order(candidates)
      return candidates if dispatch_policy == "fifo" || candidates.empty?

      served = lambda do |column, ids|
        AiAudioTranscriptionBatch.joins(:ai_audio_job).where(ai_audio_jobs: { column => ids.uniq })
          .group("ai_audio_jobs.#{column}").maximum(:claimed_at)
      end
      organizations = served.call(:organization_id, candidates.map(&:dispatch_organization_id))
      members = served.call(:organization_membership_id, candidates.map(&:dispatch_membership_id))
      never = Time.zone.at(0)
      candidates.sort_by do |candidate|
        [ organizations[candidate.dispatch_organization_id] || never, members[candidate.dispatch_membership_id] || never,
          candidate.available_at, candidate.id ]
      end
    end

    def companions(lead, now)
      job = lead.ai_audio_job
      ready_batches(now).where(ai_audio_jobs: { organization_id: job.organization_id,
        organization_membership_id: job.organization_membership_id })
        .where.not(id: lead.id).order(:available_at, :id).limit(dispatch_max_batches * 3)
        .lock("FOR UPDATE SKIP LOCKED").to_a
    end

    def maximum_ms
      maximum = Integer(ENV.fetch("MITSUBACHI_GEMINI_TRANSCRIBE_BATCH_MS", TranscriptionBatchPlan::MAXIMUM_MS.to_s), exception: false)
      maximum&.between?(1_000, TranscriptionBatchPlan::MAXIMUM_MS) ? maximum : TranscriptionBatchPlan::MAXIMUM_MS
    end

    def dispatch_window_ms
      value = Integer(ENV.fetch("MITSUBACHI_AI_DISPATCH_WINDOW_MS", DISPATCH_WINDOW_MS.to_s), exception: false)
      value&.between?(0, 60_000) ? value : DISPATCH_WINDOW_MS
    end

    def dispatch_max_batches
      value = Integer(ENV.fetch("MITSUBACHI_AI_DISPATCH_MAX_BATCHES", DISPATCH_MAX_BATCHES.to_s), exception: false)
      value&.between?(1, 100) ? value : DISPATCH_MAX_BATCHES
    end

    def dispatch_policy
      policy = ENV.fetch("MITSUBACHI_AI_DISPATCH_POLICY", "fair")
      DISPATCH_POLICIES.include?(policy) ? policy : "fair"
    end

    def repack!(batch, maximum, now, attempts:, **details)
      first, *remaining = TranscriptionBatchPlan.repack(batch.parts, maximum)
      previous_retry_count = [ batch.attempts - 1, 0 ].max
      batch.update!(**first, state: "queued", available_at: now, lease_token: nil, lease_expires_at: nil,
        attempts: attempts)
      collection = batch.ai_audio_job.ai_audio_transcription_batches
      position = collection.maximum(:position)
      remaining.each_with_index do |plan, index|
        collection.create!(**plan, position: position + index + 1, available_at: now)
      end
      audit(batch, "repacked", maximum_audio_ms: maximum, retry_count: previous_retry_count, **details)
    end

    def ready_batches(now)
      relation = AiAudioTranscriptionBatch.available(now).joins(:ai_audio_job)
        .where(ai_audio_jobs: { state: "completed", cloud_transcription_provider: "gemini_transcribe" })
      return relation unless BrowserRun.available?

      relation.where(<<~SQL)
        NOT EXISTS (
          SELECT 1 FROM ai_browser_audio_runs AS run
          WHERE run.audio_job_id = ai_audio_jobs.id AND
            (run.state IN ('interrupted', 'ended') OR (run.state = 'active' AND run.expires_at <= now()))
        )
      SQL
    end

    def eligible?(job)
      job.batch_transcription? && job.state_completed? &&
        job.organization_membership.organization_id == job.organization_id &&
        AnalysisAccess.allowed?(job.organization_membership, "transcription") &&
        ProcessingOptions.permits?(job, "transcription") &&
        !%w[interrupted ended].include?(job.browser_run_state)
    end

    def segment_ids(batch)
      batch.parts.map { |part| part.fetch("segment_id") }.uniq
    end

    def analyses_for(batch)
      AiAudioAnalysis.where(ai_audio_segment_id: batch.ai_audio_job.ai_audio_segments.where(id: segment_ids(batch)).select(:id)).to_a
    end

    def inputs_for(batch)
      job = batch.ai_audio_job
      raise Unavailable unless eligible?(job)

      analyses = analyses_for(batch).index_by(&:ai_audio_segment_id)
      paths = job.ai_audio_segments.where(id: segment_ids(batch)).to_h do |segment|
        item = job.organization.drive_items.active.find(segment.drive_item_id)
        raise Unavailable unless analyses[segment.id]&.source_sha256 == item.file_hash

        [ segment.id, AudioSource.path!(item) ]
      end
      batch.parts.map { |part| part.merge("source_path" => paths.fetch(part.fetch("segment_id"))) }
    end

    def with_lease(id, token, lock_job: false, allow_completed: false)
      batch = AiAudioTranscriptionBatch.find(id)
      AiAudioTranscriptionBatch.transaction do
        batch.ai_audio_job.lock! if lock_job
        batch.lock!
        next if allow_completed && batch.state == "completed"

        unless batch.state == "running" && batch.lease_expires_at&.future? &&
            batch.lease_token.present? && ActiveSupport::SecurityUtils.secure_compare(batch.lease_token, token.to_s)
          raise Unavailable
        end

        yield batch
      end
    end

    def validate_results!(batch, results)
      unless results.is_a?(Array) && results.length == batch.parts.length
        raise InvalidResult
      end

      results.zip(batch.parts).map do |result, part|
        raise InvalidResult unless result.is_a?(Hash) && result.slice("segment_id", "source_start_ms") == part.slice("segment_id", "source_start_ms")

        text, silence, language, timestamps = result.values_at("text", "silence", "language", "timestamps")
        unless text.is_a?(String) && text.length <= MAX_PART_TEXT &&
            [ true, false ].include?(silence) && silence == text.blank? &&
            (language.nil? || (language.is_a?(String) && language.match?(/\A[a-zA-Z0-9-]{1,32}\z/)))
          raise InvalidResult
        end
        duration = part.fetch("source_end_ms") - part.fetch("source_start_ms")
        TranscriptionSegments.validate!(timestamps, duration)
        raise InvalidResult if !silence && timestamps.blank?

        result.slice("segment_id", "source_start_ms", "text", "silence", "language", "timestamps")
      end
    rescue TranscriptionSegments::Invalid
      raise InvalidResult
    end

    def save_segment!(analysis, related)
      return if analysis.transcription_state == "succeeded"

      id = analysis.ai_audio_segment_id
      required = related.select { |batch| segment_ids(batch).include?(id) }
      return unless required.all? { |batch| batch.state == "completed" }

      parts = required.flat_map(&:results).select { |part| part.fetch("segment_id") == id }.sort_by { |part| part.fetch("source_start_ms") }
      text = parts.filter_map { |part| part.fetch("text").presence }.join("\n")
      timestamps = parts.flat_map do |part|
        offset = part.fetch("source_start_ms") / 1000.0
        Array(part["timestamps"]).map { |item| item.merge("start" => item.fetch("start") + offset, "end" => item.fetch("end") + offset) }
      end
      if timestamps.size > 256
        timestamps = timestamps.each_slice((timestamps.size / 256.0).ceil).map do |group|
          { "start" => group.first.fetch("start"), "end" => group.last.fetch("end"),
            "text" => group.pluck("text").join(" ") }
        end
      end
      [ 24, 12, 6, 3, 1 ].each do |limit|
        break if timestamps.to_json.bytesize <= 32.kilobytes

        timestamps.each { |span| span["text"] = span.fetch("text").truncate(limit, omission: "") }
      end
      analysis.update!(transcription_state: "succeeded", transcription: text, transcription_model: MODEL,
        language: parts.filter_map { |part| part["language"] }.first, transcription_segments: timestamps,
        transcribed_at: Time.current, error_code: nil)
      analysis.ai_audio_analysis_usages.where(operation: "transcription", model: MODEL, state: "reserved").update_all(state: "consumed")
      if analysis.correction_requested && text.length > SegmentAnalyses::MAX_TEXT
        # Keep the complete transcription even when the existing correction API
        # cannot accept a transcript of this length.
        analysis.update!(summary_state: "failed", correction_requested: false, error_code: "transcription_limit")
        AnalysisLog.record(analysis, "failed", "summary", reason: "transcription_limit")
      else
        SegmentAnalyses.new.enqueue_requested_summary!(analysis)
      end
    end

    def finish_failure!(batch, reason, retryable:, **details)
      batch.update!(state: "failed", retryable: retryable, lease_token: nil, lease_expires_at: nil)
      analyses_for(batch).each do |analysis|
        analysis.with_lock do
          next if analysis.transcription_state == "succeeded"

          analysis.update!(transcription_state: "failed", error_code: "analysis_failed")
          analysis.ai_audio_analysis_usages.where(operation: "transcription", model: MODEL, state: "reserved").update_all(state: "unknown")
        end
      end
      audit(batch, "failed", reason: reason, retryable: retryable, **details)
    end

    def metrics(payload)
      metrics = {}
      request_id = payload["gateway_request_id"]
      if request_id.is_a?(String) && request_id.match?(/\A[0-9a-f-]{36}\z/i)
        metrics[:gateway_request_id] = request_id
      end
      dispatch = payload["dispatch_id"]
      metrics[:dispatch_id] = dispatch if dispatch.is_a?(String) && dispatch.match?(/\A[0-9a-f-]{36}\z/i)
      %w[estimated_input_tokens input_tokens output_tokens request_count elapsed_ms dispatch_size].each_with_object(metrics) do |key, data|
        value = payload[key]
        data[key.to_sym] = value if value.is_a?(Integer) && value.between?(0, 1_000_000_000)
      end
    end

    def failure_details(payload, code)
      source = payload["failure_source"]
      details = { failure_code: code, failure_source: %w[gateway gemini].include?(source) ? source : "mitsubachi" }
      %w[gateway_status provider_status].each do |key|
        value = payload[key]
        details[key.to_sym] = value if value.is_a?(Integer) && value.between?(100, 599)
      end
      status = payload["provider_rpc_status"]
      if %w[CANCELLED UNKNOWN INVALID_ARGUMENT DEADLINE_EXCEEDED NOT_FOUND ALREADY_EXISTS PERMISSION_DENIED RESOURCE_EXHAUSTED FAILED_PRECONDITION ABORTED OUT_OF_RANGE UNIMPLEMENTED INTERNAL UNAVAILABLE DATA_LOSS UNAUTHENTICATED].include?(status)
        details[:provider_rpc_status] = status
      end
      details
    end

    def audit(batch, event, **details)
      job = batch.ai_audio_job
      metadata = { provider: job.cloud_transcription_provider, batch_id: batch.id,
        segment_count: segment_ids(batch).size, audio_ms: batch.duration_ms,
        retry_count: [ batch.attempts - 1, 0 ].max, quota_wait_ms: batch.quota_wait_ms, **details }
      AiAuditEvent.create!(organization_id: job.organization_id, actor_user_id: job.organization_membership.user_id,
        audio_job_id: job.id, event: event, operation: "transcription", details: metadata)
      Rails.logger.info({ event: "audio_batch.#{event}", organization_id: job.organization_id, audio_job_id: job.id, **metadata }.to_json)
    end
  end
end
