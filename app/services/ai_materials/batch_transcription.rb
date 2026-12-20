module AiMaterials
  class BatchTranscription
    # The model a batch is planned and reserved for. The model the Gateway
    # actually used, reported with each result, is what the analysis, the
    # consumed reservation and the audit record.
    MODEL = "gemini-transcribe-1"
    # The Go worker decides whether a failure is retried and when. This ceiling
    # matches its limit and also stops batches whose worker never reports back.
    MAX_ATTEMPTS = 3
    LEASE = 15.minutes
    # Bulk leases are bounded so one call stays short and its row locks brief.
    MAX_LEASE = 100
    LEASE_ORDERS = %w[fair fifo].freeze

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

    # Leases up to limit ready batches with a few statements, whatever the
    # count. The Go worker decides how to group, order and send them; this
    # only keeps one owner from taking every lease (per_owner) and, with
    # "fair", starts with the organization and then the member served longest
    # ago. Each batch names its organization and member, and keeps its own
    # lease, attempts and outcome.
    def lease(limit:, per_owner:, order: "fair")
      unless [ limit, per_owner ].all? { |value| value.is_a?(Integer) && value.between?(1, MAX_LEASE) } && LEASE_ORDERS.include?(order)
        raise InvalidResult
      end

      now = Time.current
      AiAudioTranscriptionBatch.transaction do
        ids = lease_candidates(now, limit, per_owner, order)
        next [] if ids.empty?

        locked = ready_batches(now).where(id: ids).lock("FOR UPDATE OF ai_audio_transcription_batches SKIP LOCKED")
          .includes(ai_audio_job: [ :organization, { organization_membership: :user } ]).index_by(&:id)
        lease_all!(ids.filter_map { |id| locked[id] }, now)
      end
    end

    # Permits leased batches in one transaction, checking each organization's
    # allocation once instead of once per segment. A batch is admitted whole
    # or not at all. Answers one entry per requested batch: permitted;
    # unavailable when the lease or the source is gone (nothing to report);
    # deferred with retry_at when the allocation recovers then (the worker
    # reports the wait); or rejected when it never will (the batch is finished).
    def permit_all(leases)
      requested = lease_entries(leases)
      AiAudioTranscriptionBatch.transaction do
        batches = AiAudioTranscriptionBatch.where(id: requested.keys).order(:id).lock
          .includes(ai_audio_job: [ :organization, { organization_membership: :user } ]).index_by(&:id)
        answers = {}
        live = requested.filter_map do |id, token|
          batch = batches[id]
          next batch if batch && leased?(batch, token)

          answers[id] = { id: id, status: "unavailable" }
          nil
        end
        inputs = inputs_for_all(live)
        live, gone = live.partition { |batch| inputs[batch.id] }
        gone.each { |batch| answers[batch.id] = { id: batch.id, status: "unavailable" } }
        segments = live.flat_map { |batch| segment_ids(batch) }.uniq
        analyses = AiAudioAnalysis.where(ai_audio_segment_id: segments).order(:id).lock
          .includes(ai_audio_segment: :ai_audio_job).index_by(&:ai_audio_segment_id)
        usages = AiAudioAnalysisUsage.where(ai_audio_analysis_id: analyses.values.map(&:id), operation: "transcription").where.not(model: UsageBudget::TRANSCRIPTION_MODEL)
          .group_by(&:ai_audio_analysis_id)
        groups = live.map do |batch|
          members = segment_ids(batch).map { |id| analyses.fetch(id) }
          { key: batch.id, job: batch.ai_audio_job, analyses: members.reject { |analysis| usages.fetch(analysis.id, []).any? { |usage| usage.state == "consumed" } },
            reserved: members.flat_map { |analysis| usages.fetch(analysis.id, []).select { |usage| usage.state == "reserved" } } }
        end
        refusals = UsageBudget.new.admit_groups!(groups, "transcription")
        live.each do |batch|
          if (limit = refusals[batch.id])&.recoverable?
            # The worker reports the wait (#fail with quota), as for a provider quota.
            answers[batch.id] = { id: batch.id, status: "deferred", reason: "analysis_limit", retry_at: limit.recovers_at.utc.iso8601 }
          elsif limit
            finish_failure!(batch, "analysis_limit", retryable: true, **limit.details)
            answers[batch.id] = { id: batch.id, status: "rejected", reason: "analysis_limit" }
          else
            answers[batch.id] = { id: batch.id, status: "permitted" }
          end
        end
        requested.keys.map { |id| answers.fetch(id) }
      end
    end

    # Reports several leased batches. Each report commits on its own, so one
    # that no longer holds its lease does not undo the others. An outcome is
    # completed (with the result), failed (with the failure, as #fail), or
    # released: the worker gives the lease back unused, without an attempt.
    def report_all(reports)
      raise InvalidResult unless reports.is_a?(Array) && reports.length.between?(1, MAX_LEASE)
      reports.each do |report|
        unless report.is_a?(Hash) && report["id"].is_a?(Integer) && report["lease_token"].is_a?(String) &&
            %w[completed failed released].include?(report["outcome"]) && (report["outcome"] == "released" || report["payload"].is_a?(Hash))
          raise InvalidResult
        end
      end

      reports.map do |report|
        id, token, outcome, payload = report.values_at("id", "lease_token", "outcome", "payload")
        case outcome
        when "completed" then complete(id, token, payload)
        when "failed" then fail(id, token, payload)
        else release(id, token)
        end
        { id: id, status: "saved" }
      rescue Unavailable, ActiveRecord::RecordNotFound
        { id: id, status: "unavailable" }
      rescue InvalidResult
        { id: id, status: "invalid" }
      end
    end

    def permit(id, token)
      with_lease(id, token) do |batch|
        inputs_for(batch)
        analyses_for(batch).sort_by(&:id).each do |analysis|
          analysis.with_lock do
            usages = analysis.ai_audio_analysis_usages.where(operation: "transcription").where.not(model: UsageBudget::TRANSCRIPTION_MODEL)
            next if usages.where(state: "consumed").exists?

            usage = usages.find_by(state: "reserved") || UsageBudget.new.reserve!(analysis, "transcription")
            UsageBudget.new.admit!(usage)
          end
        end
      end
    end

    def complete(id, token, payload)
      with_lease(id, token, lock_job: true, allow_completed: true) do |batch|
        analyses = analyses_for(batch)
        verify_sources!(batch, analyses)
        model = AnalysisWorker.model_name(payload["model"])
        results = validate_results!(batch, payload["parts"]).map { |part| model ? part.merge("model" => model) : part }
        batch.update!(state: "completed", results: results, lease_token: nil, lease_expires_at: nil)
        related = batch.ai_audio_job.ai_audio_transcription_batches.order(:position).to_a
        analyses.sort_by(&:id).each do |analysis|
          analysis.with_lock { save_segment!(analysis, related) }
        end
        audit(batch, "completed", **metrics(payload))
        AudioMetrics.transcription_finished!(batch.ai_audio_job)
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
          # analysis_limit はテナントの利用枠（組織の上限）による待機。ポリシーを緩めたときに再評価する。
          batch.update!(state: "quota_waiting", available_at: retry_at, lease_token: nil, lease_expires_at: nil,
            attempts: batch.attempts - 1, quota_wait_started_at: now, allocation_wait: code == "analysis_limit")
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
        # 利用枠待ちの取り消しで止めた全体補正も、文字起こしと一緒に再開する。
        CollectionReview.resume_cancelled(job.id)
      end
      true
    end

    private

    def release(id, token)
      with_lease(id, token) do |batch|
        batch.update!(state: "queued", available_at: Time.current, lease_token: nil, lease_expires_at: nil,
          attempts: [ batch.attempts - 1, 0 ].max)
        audit(batch, "released")
      end
    end

    def lease_entries(leases)
      raise InvalidResult unless leases.is_a?(Array) && leases.length.between?(1, MAX_LEASE)

      leases.to_h do |lease|
        raise InvalidResult unless lease.is_a?(Hash) && lease["id"].is_a?(Integer) && lease["lease_token"].is_a?(String)

        [ lease["id"], lease["lease_token"] ]
      end
    end

    def leased?(batch, token)
      batch.state == "running" && batch.lease_expires_at&.future? && batch.lease_token.present? &&
        ActiveSupport::SecurityUtils.secure_compare(batch.lease_token, token)
    end

    # Ids of the batches to lease, in the order to lease them.
    def lease_candidates(now, limit, per_owner, order)
      connection = AiAudioTranscriptionBatch.connection
      ready = ready_batches(now).select(
        "ai_audio_transcription_batches.id, ai_audio_transcription_batches.available_at, " \
        "ai_audio_jobs.organization_id AS organization_id, ai_audio_jobs.organization_membership_id AS membership_id, " \
        "row_number() OVER (PARTITION BY ai_audio_jobs.organization_id, ai_audio_jobs.organization_membership_id " \
        "ORDER BY ai_audio_transcription_batches.available_at, ai_audio_transcription_batches.id) AS owner_rank"
      ).to_sql
      sql = if order == "fifo"
        <<~SQL
          SELECT id FROM (#{ready}) AS ready WHERE owner_rank <= $1
          ORDER BY available_at, id LIMIT $2
        SQL
      else
        # Only recent turns matter, which keeps the look-up on the index.
        <<~SQL
          WITH ready AS (#{ready}),
          served AS (
            SELECT job.organization_id, job.organization_membership_id AS membership_id, max(batch.claimed_at) AS served_at
            FROM ai_audio_transcription_batches AS batch
            JOIN ai_audio_jobs AS job ON job.id = batch.ai_audio_job_id
            WHERE batch.claimed_at > $3
              AND job.organization_id IN (SELECT organization_id FROM ready)
            GROUP BY 1, 2
          ),
          organizations AS (SELECT organization_id, max(served_at) AS served_at FROM served GROUP BY 1)
          SELECT ready.id FROM ready
          LEFT JOIN organizations USING (organization_id)
          LEFT JOIN served USING (organization_id, membership_id)
          WHERE ready.owner_rank <= $1
          ORDER BY organizations.served_at NULLS FIRST, served.served_at NULLS FIRST, ready.available_at, ready.id
          LIMIT $2
        SQL
      end
      binds = [ bind("per_owner", per_owner, ActiveModel::Type::Integer.new), bind("limit", limit, ActiveModel::Type::Integer.new) ]
      binds << bind("served_since", now - 1.day, ActiveRecord::Type::DateTime.new) unless order == "fifo"
      connection.select_values(sql, "AI transcription lease candidates", binds).map(&:to_i)
    end

    def bind(name, value, type)
      ActiveRecord::Relation::QueryAttribute.new(name, value, type)
    end

    # Leases the locked batches in one statement and audits them in another.
    def lease_all!(batches, now)
      exhausted, batches = batches.partition { |batch| batch.attempts >= MAX_ATTEMPTS }
      exhausted.each { |batch| finish_failure!(batch, "lease_expired", retryable: true) }
      inputs = inputs_for_all(batches)
      unavailable, batches = batches.partition { |batch| inputs[batch.id].nil? }
      unavailable.each { |batch| finish_failure!(batch, "source_unavailable", retryable: false) }
      return [] if batches.empty?

      tokens = batches.to_h { |batch| [ batch.id, SecureRandom.uuid ] }
      connection = AiAudioTranscriptionBatch.connection
      time = ActiveRecord::Type::DateTime.new
      binds = [ bind("now", now, time), bind("lease_expires_at", now + LEASE, time),
        bind("ids", "{#{tokens.keys.join(",")}}", ActiveModel::Type::String.new),
        bind("tokens", "{#{tokens.values.join(",")}}", ActiveModel::Type::String.new) ]
      rows = connection.select_rows(<<~SQL, "AI transcription lease", binds).to_h { |id, attempts, waited| [ id.to_i, [ attempts.to_i, waited.to_i ] ] }
        UPDATE ai_audio_transcription_batches AS batch
        SET state = 'running', lease_token = lease.token, lease_expires_at = $2,
            attempts = batch.attempts + 1, claimed_at = $1, updated_at = $1,
            quota_wait_ms = batch.quota_wait_ms + COALESCE(GREATEST(0, ROUND(EXTRACT(EPOCH FROM
              ($1::timestamp - batch.quota_wait_started_at)) * 1000))::bigint, 0),
            quota_wait_started_at = NULL
        FROM unnest($3::bigint[], $4::uuid[]) AS lease(id, token)
        WHERE batch.id = lease.id
        RETURNING batch.id, batch.attempts, batch.quota_wait_ms
      SQL
      events = batches.map do |batch|
        attempts, waited = rows.fetch(batch.id)
        job = batch.ai_audio_job
        details = { provider: job.cloud_transcription_provider, batch_id: batch.id, segment_count: segment_ids(batch).size,
          audio_ms: batch.duration_ms, retry_count: [ attempts - 1, 0 ].max, quota_wait_ms: waited }
        Rails.logger.info({ event: "audio_batch.claimed", organization_id: job.organization_id, audio_job_id: job.id, **details }.to_json)
        { organization_id: job.organization_id, actor_user_id: job.organization_membership.user_id, audio_job_id: job.id,
          event: "claimed", operation: "transcription", details: details, created_at: now }
      end
      AiAuditEvent.insert_all!(events)
      batches.map do |batch|
        job = batch.ai_audio_job
        { id: batch.id, job_id: job.id, organization_id: job.organization_id, membership_id: job.organization_membership_id,
          lease_token: tokens.fetch(batch.id), duration_ms: batch.duration_ms, attempt: rows.fetch(batch.id).first,
          audio_speed: job.audio_speed, parts: inputs.fetch(batch.id) }
      end
    end

    # Source parts of each batch, or nil for a batch that may not run. Loads
    # segments, analyses and files for all the batches at once.
    def inputs_for_all(batches)
      eligible = batches.map(&:ai_audio_job).uniq.to_h { |job| [ job.id, eligible?(job) ] }
      ids = batches.flat_map { |batch| segment_ids(batch) }.uniq
      segments = AiAudioSegment.where(id: ids).index_by(&:id)
      analyses = AiAudioAnalysis.where(ai_audio_segment_id: ids).index_by(&:ai_audio_segment_id)
      # Only files of the batches' own organizations; each part is checked
      # against its job's organization again below.
      items = DriveItem.active.where(organization_id: batches.map { |batch| batch.ai_audio_job.organization_id }.uniq,
        id: segments.values.map(&:drive_item_id).uniq).index_by(&:id)
      paths = {}
      batches.to_h do |batch|
        job = batch.ai_audio_job
        parts = batch.parts.map do |part|
          segment = segments[part.fetch("segment_id")]
          item = segment && items[segment.drive_item_id]
          unless eligible.fetch(job.id) && segment&.ai_audio_job_id == job.id && item&.organization_id == job.organization_id &&
              analyses[segment.id]&.source_sha256 == item.file_hash
            raise Unavailable
          end

          part.merge("source_path" => paths[item.id] ||= AudioSource.segment_audio_path!(segment, item))
        end
        [ batch.id, parts ]
      rescue Unavailable, AudioSource::Unsupported, AudioSource::TooLarge, ActiveRecord::RecordNotFound
        [ batch.id, nil ]
      end
    end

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
        lease_token: batch.lease_token, duration_ms: batch.duration_ms, attempt: batch.attempts, audio_speed: batch.ai_audio_job.audio_speed, parts: inputs }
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

        [ segment.id, AudioSource.segment_audio_path!(segment, item) ]
      end
      batch.parts.map { |part| part.merge("source_path" => paths.fetch(part.fetch("segment_id"))) }
    end

    # Results are saved only while the job may still run and every source is
    # the version that was sent. The files themselves are not read again.
    def verify_sources!(batch, analyses)
      job = batch.ai_audio_job
      raise Unavailable unless eligible?(job)

      segments = job.ai_audio_segments.where(id: segment_ids(batch)).to_a
      items = job.organization.drive_items.active.where(id: segments.map(&:drive_item_id)).index_by(&:id)
      by_segment = analyses.index_by(&:ai_audio_segment_id)
      unless segments.size == segment_ids(batch).size &&
          segments.all? { |segment| by_segment[segment.id]&.source_sha256.present? && by_segment[segment.id].source_sha256 == items[segment.drive_item_id]&.file_hash }
        raise Unavailable
      end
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
        unless text.is_a?(String) &&
            [ true, false ].include?(silence) && silence == text.blank? &&
            (language.nil? || (language.is_a?(String) && language.match?(/\A[a-zA-Z0-9-]{1,32}\z/)))
          raise InvalidResult
        end
        duration = part.fetch("source_end_ms") - part.fetch("source_start_ms")
        timestamps = TranscriptionSegments.validate!(timestamps, duration)
        raise InvalidResult if !silence && timestamps.blank?

        result.slice("segment_id", "source_start_ms", "text", "silence", "language", "timed_spans_complete").merge("timestamps" => timestamps)
      end
    rescue TranscriptionSegments::Invalid
      raise InvalidResult
    end

    # 1つの区間の範囲は1続きの音声を間で切っただけなので、改行を入れずにつなぐ。各範囲の文字起こしは前後の
    # 空白を除いてあるので、英数字どうしが接するところにだけ空白を入れる。
    def join_ranges(texts)
      texts.inject("") do |text, piece|
        text.match?(/[A-Za-z0-9]\z/) && piece.match?(/\A[A-Za-z0-9]/) ? "#{text} #{piece}" : text + piece
      end
    end

    def save_segment!(analysis, related)
      return if analysis.transcription_state == "succeeded"

      id = analysis.ai_audio_segment_id
      required = related.select { |batch| segment_ids(batch).include?(id) }
      return unless required.all? { |batch| batch.state == "completed" }

      parts = required.flat_map(&:results).select { |part| part.fetch("segment_id") == id }.sort_by { |part| part.fetch("source_start_ms") }
      text = join_ranges(parts.filter_map { |part| part.fetch("text").presence })
      item_start_ms = analysis.ai_audio_segment.item_start_ms
      timestamps = parts.flat_map do |part|
        offset_ms = part.fetch("source_start_ms") - item_start_ms
        Array(part["timestamps"]).map do |item|
          # Source offsets are integer milliseconds. Restore them once before
          # exposing seconds in the legacy JSON; source_ranges remain absolute.
          start_ms = (item.fetch("start") * 1000).round + offset_ms
          end_ms = (item.fetch("end") * 1000).round + offset_ms
          item.merge("start" => start_ms / 1000.0, "end" => end_ms / 1000.0)
        end
      end
      model = parts.filter_map { |part| part["model"] }.uniq.join(",").presence
      analysis.update!(transcription_state: "succeeded", transcription: text, transcription_model: model,
        language: parts.filter_map { |part| part["language"] }.first, transcription_segments: timestamps,
        transcribed_at: Time.current, error_code: nil)
      TranscriptSpans.replace!(analysis, complete: parts.all? { |part| part["timed_spans_complete"] == true })
      analysis.ai_audio_analysis_usages.where(operation: "transcription", state: "reserved")
        .where.not(model: UsageBudget::TRANSCRIPTION_MODEL).update_all({ state: "consumed", model: model }.compact)
      SegmentAnalyses.new.enqueue_requested_summary!(analysis)
    end

    def finish_failure!(batch, reason, retryable:, **details)
      batch.update!(state: "failed", retryable: retryable, lease_token: nil, lease_expires_at: nil)
      analyses_for(batch).each do |analysis|
        analysis.with_lock do
          next if analysis.transcription_state == "succeeded"

          analysis.update!(transcription_state: "failed", error_code: "analysis_failed")
          analysis.ai_audio_analysis_usages.where(operation: "transcription", state: "reserved")
        .where.not(model: UsageBudget::TRANSCRIPTION_MODEL).update_all(state: "unknown")
        end
      end
      audit(batch, "failed", reason: reason, retryable: retryable, **details)
      AudioMetrics.transcription_finished!(batch.ai_audio_job)
    end

    def metrics(payload)
      metrics = {}
      request_id = payload["gateway_request_id"]
      if request_id.is_a?(String) && request_id.match?(/\A[0-9a-f-]{36}\z/i)
        metrics[:gateway_request_id] = request_id
      end
      model = AnalysisWorker.model_name(payload["model"])
      metrics[:model] = model if model
      dispatch = payload["dispatch_id"]
      metrics[:dispatch_id] = dispatch if dispatch.is_a?(String) && dispatch.match?(/\A[0-9a-f-]{36}\z/i)
      %w[estimated_input_tokens input_tokens output_tokens request_count elapsed_ms dispatch_size].each_with_object(metrics) do |key, data|
        value = payload[key]
        data[key.to_sym] = value if value.is_a?(Integer) && value.between?(0, 1_000_000_000)
      end
      # この試行で提供元へ送った長さ（このバッチの分と要求全体）・音声作成と文字起こしの時間。
      metrics.merge(AudioMetrics.sent(payload), PlaybackMetrics.from(payload))
    end

    def failure_details(payload, code)
      source = payload["failure_source"]
      details = { failure_code: code, failure_source: %w[gateway gemini].include?(source) ? source : "mitsubachi" }
      klass = payload["failure_class"]
      details[:failure_class] = klass if AnalysisWorker::FAILURE_CLASSES.include?(klass)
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
      # audio_ms はバッチの時間軸（区間の間の空白を含む）。recognition_ms がその中の処理対象。
      metadata = { provider: job.cloud_transcription_provider, batch_id: batch.id,
        segment_count: segment_ids(batch).size, audio_ms: batch.duration_ms, **AudioMetrics.batch(batch),
        retry_count: [ batch.attempts - 1, 0 ].max, quota_wait_ms: batch.quota_wait_ms, **details }
      AiAuditEvent.create!(organization_id: job.organization_id, actor_user_id: job.organization_membership.user_id,
        audio_job_id: job.id, event: event, operation: "transcription", details: metadata)
      Rails.logger.info({ event: "audio_batch.#{event}", organization_id: job.organization_id, audio_job_id: job.id, **metadata }.to_json)
    end
  end
end
