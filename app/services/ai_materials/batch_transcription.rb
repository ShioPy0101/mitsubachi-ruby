module AiMaterials
  class BatchTranscription
    # The model a batch is planned and reserved for. The model the Gateway
    # actually used, reported with each result, is what the analysis, the
    # consumed reservation and the audit record.
    MODEL = "gemini-transcribe-1"
    # The Go worker decides whether a failure is retried and when. This ceiling
    # matches its limit and also stops batches whose worker never reports back.
    MAX_ATTEMPTS = 3
    # One request carries less than an hour of audio (Go plans within it).
    MAXIMUM_MS = 3_599_000
    # Go は、元音声が PAUSE_MS 以上途切れる範囲どうしの間に無音を入れる。長さは元の間隔のままで、ジョブの
    # maximum_pause_ms（共通設定）まで。発話の切れ目が送信音声でも分かるようにするため（Go の audio.PauseLimit と同じ決まり）。
    # 1つの要求にまとめた録音どうしの間は、元の間隔に関係なく PAUSE_MS（Go の GroupPaddingMS）。
    PAUSE_MS = 250
    MAX_BATCHES = 1_000
    LEASE = 15.minutes
    # Bulk leases are bounded so one call stays short and its row locks brief.
    MAX_LEASE = 100
    LEASE_ORDERS = %w[fair fifo].freeze
    # まだ結果の出ていないバッチの状態。
    UNFINISHED_STATES = %w[queued running quota_waiting].freeze
    # When each organization and member of ready was last served, for the
    # "fair" order ($1: since when). Only recent turns matter, which keeps the
    # look-up on the index.
    SERVED_SQL = <<~SQL.freeze
      served AS (
        SELECT job.organization_id, job.organization_membership_id AS membership_id, max(batch.claimed_at) AS served_at
        FROM ai_audio_transcription_batches AS batch
        JOIN ai_audio_jobs AS job ON job.id = batch.ai_audio_job_id
        WHERE batch.claimed_at > $1
          AND job.organization_id IN (SELECT organization_id FROM ready)
        GROUP BY 1, 2
      ),
      organizations AS (SELECT organization_id, max(served_at) AS served_at FROM served GROUP BY 1)
    SQL

    class Unavailable < StandardError; end
    class InvalidResult < StandardError; end

    # planned: the requests Go planned from the recording's recognition
    # ranges, on the source timeline. A material none of them touches had
    # nothing to send: it is finished at once, without text.
    def enqueue!(job, segments, planned)
      return if segments.empty?

      plans = begin
        self.class.plan!(planned, segments, maximum_pause_ms: job.maximum_pause_ms)
      rescue InvalidResult
        raise WorkerJobs::InvalidOutput
      end
      analyses = segments.map do |segment|
        segment.create_ai_audio_analysis!(source_sha256: segment.drive_item.file_hash,
          transcription_state: "queued", transcription_method: "cloud", correction_requested: job.processing_options.fetch("gemini"))
      end
      plans.each_with_index do |plan, index|
        job.ai_audio_transcription_batches.create!(**plan, position: index + 1, available_at: Time.current)
      end
      covered = plans.flat_map { |plan| plan[:segment_ids] }.to_set
      analyses.reject { |analysis| covered.include?(analysis.ai_audio_segment_id) }.each { |analysis| save_segment!(analysis, []) }
    end

    # Checks the planned requests: each one's parts lie back to back from 0,
    # each part as long as its source range, the source ranges in order,
    # never overlapping, and inside the materials. Returns the rows to
    # create, with the materials each request touches.
    def self.plan!(planned, segments, maximum_pause_ms:)
      raise InvalidResult unless planned.is_a?(Array) && planned.size <= MAX_BATCHES

      ordered = segments.sort_by(&:start_ms)
      cursor = 0
      planned.map do |batch|
        raise InvalidResult unless batch.is_a?(Hash) && batch["parts"].is_a?(Array) && batch["parts"].any?

        sent = 0
        parts = batch["parts"].map do |part|
          raise InvalidResult unless part.is_a?(Hash)

          start, finish, from, to = part.values_at("start_ms", "end_ms", "source_start_ms", "source_end_ms")
          # 範囲は 0 から順に、隙間なく並ぶか、元音声が途切れるところで決まった長さだけ空ける。
          paused = [ start, from ].all?(Integer) && sent.positive? && planned_pause?(start - sent, from - cursor, maximum_pause_ms)
          unless [ start, finish, from, to ].all?(Integer) && (start == sent || paused) && finish > start && to - from == finish - start && from >= cursor &&
              ordered.sum { |segment| [ [ to, segment.end_ms ].min - [ from, segment.start_ms ].max, 0 ].max } == to - from
            raise InvalidResult
          end

          sent, cursor = finish, to
          { "start_ms" => start, "end_ms" => finish, "source_start_ms" => from, "source_end_ms" => to }
        end
        raise InvalidResult unless batch["duration_ms"].eql?(sent) && sent <= MAXIMUM_MS

        ids = ordered.select { |segment| parts.any? { |part| part["source_start_ms"] < segment.end_ms && part["source_end_ms"] > segment.start_ms } }.map(&:id)
        { duration_ms: sent, parts: parts, segment_ids: ids }
      end
    end

    # 元音声で gap だけ離れた範囲の間に、Go が pause の無音を入れることがあるか。
    #
    # 一律に PAUSE_MS を入れる計画も受け付ける。maximum_pause_ms を知らない Go が、配備の途中や戻したときに計画した
    # 分割や組み直しを拒否して、ジョブを失敗させないため。
    def self.planned_pause?(pause, gap, maximum_pause_ms)
      gap >= PAUSE_MS && [ PAUSE_MS, [ gap, maximum_pause_ms ].min ].include?(pause)
    end

    # バッチの範囲が元音声のどこを占めるか。分け方だけが違う計画どうしを比べる。
    def self.source_ranges(parts)
      TranscriptWords.merge_ranges(parts.map { |part| part.values_at("source_start_ms", "source_end_ms") })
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
          .includes(:ai_audio_transcription_request, ai_audio_job: [ :organization, { organization_membership: :user } ]).index_by(&:id)
        lease_all!(ids.filter_map { |id| locked[id] }, now)
      end
    end

    # Leases up to limit planned requests of batch submissions: every ready
    # batch of a request together, so the plan survives a restart of the
    # worker. The order is as for "fair" above.
    #
    # 1つの要求の組は、1つの Worker に全部渡すか、まったく渡さないかのどちらか。バッチの行だけを SKIP LOCKED で
    # 取ると、同時に呼んだ Worker が組の一部ずつを受け取り、別々の要求として送ってしまう。
    def lease_groups(limit:)
      raise InvalidResult unless limit.is_a?(Integer) && limit.between?(1, MAX_LEASE)

      now = Time.current
      AiAudioTranscriptionBatch.transaction do
        requests = lease_group_candidates(now, limit)
        next [] if requests.empty?

        held = SubmissionPlan.try_lock(requests.map(&:first).uniq)
        lease_all!(lock_requests(requests.select { |submission_id, _| held.include?(submission_id) }, now), now)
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
        permitted = answers.values.select { |answer| answer[:status] == "permitted" }.map { |answer| answer[:id] }
        if permitted.any?
          # Permitted: from now on the provider may have been asked. Whether it
          # answered is known by the saved request the batch points to.
          AiAudioTranscriptionBatch.where(id: permitted).update_all(permitted_at: Time.current, updated_at: Time.current)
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
        reject!(id, token, payload) if outcome == "completed"
        { id: id, status: "invalid" }
      end
    end

    # Saves the requests Go sent to the provider and their HTTP 2xx answers,
    # before Go uses them (see TranscriptionRequests).
    def record_request(payload)
      TranscriptionRequests.record!(payload)
    end

    def permit(id, token)
      with_lease(id, token) do |batch|
        raise Unavailable unless source_path(batch.ai_audio_job)
        batch.update!(permitted_at: Time.current)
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
        verify_sources!(batch)
        results = validate_results!(batch, payload)
        request = TranscriptionRequests.link(batch, payload) || batch.ai_audio_transcription_request_id
        TranscriptWords.store_batch!(batch, payload["words"], time_basis: results["provider_times"] == "gateway" ? "reported" : "provider")
        # superseded and exclusive come only from workers before every answer was kept as it is.
        superseded = Array(batch.results&.fetch("superseded", nil))
        batch.update!(state: "completed", results: results.merge("superseded" => superseded + Array(results["superseded"])),
          exclusive: batch.exclusive || payload["exclusive"] == true, lease_token: nil, lease_expires_at: nil,
          ai_audio_transcription_request_id: request)
        related = batch.ai_audio_job.ai_audio_transcription_batches.order(:position).to_a
        analyses_for(batch).sort_by(&:id).each do |analysis|
          analysis.with_lock { save_segment!(analysis, related) }
        end
        TranscriptSentences.rebuild!(batch.ai_audio_job)
        audit(batch, "completed", **metrics(payload), **TranscriptRecovery.facts(results["recovery"]))
        AudioMetrics.transcription_finished!(batch.ai_audio_job)
      end
    rescue TranscriptWords::Invalid
      raise InvalidResult
    end

    def fail(id, token, payload)
      # 組み直すと組の番号を採るので、ジョブより先に submission をロックする。
      with_lease(id, token, lock_job: true, lock_submission: payload["replacement"].is_a?(Array)) do |batch|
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
        recovery = TranscriptRecovery.batch(payload["recovery"])
        details = metrics(payload).merge(failure_details(payload, code), TranscriptRecovery.facts(recovery))
        maximum = payload["maximum_audio_ms"]
        keep_superseded!(batch, payload)
        # 使える文字起こしが無かった理由。無音として完了させずに失敗とし、どこが欠けたかを残す。
        batch.update!(results: (batch.results || {}).merge("recovery" => recovery)) if recovery
        if (request = TranscriptionRequests.link(batch, payload))
          batch.update!(ai_audio_transcription_request_id: request)
        end
        if code == "gateway_batch_above_quota" && maximum.is_a?(Integer) && maximum.between?(1_000, batch.duration_ms - 1) &&
            payload["replacement"].is_a?(Array)
          # The Gateway rejected the size before inference and named the size
          # that fits; Go planned the batch again within it. This is the only
          # case that changes the batch layout.
          replace!(batch, payload["replacement"], maximum, now, attempts: batch.attempts - 1)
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

        SubmissionQuota.readmit!(job)
        job.await_completion_notice!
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

    # A result Ruby could not accept after the provider answered: kept as Go
    # sent it, and the batch fails without being sent again automatically. A
    # person may run it again: it then takes the saved answer, if any.
    def reject!(id, token, payload)
      with_lease(id, token, lock_job: true) do |batch|
        request = begin
          TranscriptionRequests.link(batch, payload)
        rescue InvalidResult
          nil
        end
        batch.update!(results: (batch.results || {}).merge("rejected_result" => payload),
          ai_audio_transcription_request_id: request || batch.ai_audio_transcription_request_id)
        finish_failure!(batch, "invalid_result", retryable: true, **metrics(payload))
      end
    rescue Unavailable, ActiveRecord::RecordNotFound
      nil
    end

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
        <<~SQL
          WITH ready AS (#{ready}), #{SERVED_SQL}
          SELECT ready.id FROM ready
          LEFT JOIN organizations USING (organization_id)
          LEFT JOIN served USING (organization_id, membership_id)
          WHERE ready.owner_rank <= $2
          ORDER BY organizations.served_at NULLS FIRST, served.served_at NULLS FIRST, ready.available_at, ready.id
          LIMIT $3
        SQL
      end
      binds = [ bind("per_owner", per_owner, ActiveModel::Type::Integer.new), bind("limit", limit, ActiveModel::Type::Integer.new) ]
      binds.unshift(bind("served_since", now - 1.day, ActiveRecord::Type::DateTime.new)) unless order == "fifo"
      connection.select_values(sql, "AI transcription lease candidates", binds).map(&:to_i)
    end

    # The requests to lease, as [submission id, dispatch group], in order.
    def lease_group_candidates(now, limit)
      ready = ready_batches(now, planned: true).select(
        "ai_audio_transcription_batches.id, ai_audio_transcription_batches.available_at, ai_audio_transcription_batches.dispatch_group, " \
        "ai_audio_jobs.ai_audio_submission_id AS submission_id, " \
        "ai_audio_jobs.organization_id AS organization_id, ai_audio_jobs.organization_membership_id AS membership_id"
      ).to_sql
      sql = <<~SQL
        WITH ready AS (#{ready}), #{SERVED_SQL}
        SELECT submission_id, dispatch_group FROM ready
        LEFT JOIN organizations USING (organization_id)
        LEFT JOIN served USING (organization_id, membership_id)
        GROUP BY submission_id, dispatch_group
        ORDER BY max(organizations.served_at) NULLS FIRST, max(served.served_at) NULLS FIRST,
          min(ready.available_at), submission_id, dispatch_group
        LIMIT $2
      SQL
      binds = [ bind("served_since", now - 1.day, ActiveRecord::Type::DateTime.new), bind("limit", limit, ActiveModel::Type::Integer.new) ]
      AiAudioTranscriptionBatch.connection.select_rows(sql, "AI transcription request candidates", binds).map { |row| row.map(&:to_i) }
    end

    # requests の、送れるバッチをすべてロックして順に返す。候補を選んでからロックするまでに、ほかの Worker の
    # 貸し出しや組み直しが確定していることがあるので、submission をロックした後に組を読み直す。
    # 結果の保存などがバッチを1つでもロックしていれば、その組は次の機会に回す。待つと、逆の順でロックする処理と
    # 待ち合うことがあり、残りだけを渡すと組が分かれる。
    def lock_requests(requests, now)
      return [] if requests.empty?

      ready = ready_batches(now, planned: true)
        .where(ai_audio_jobs: { ai_audio_submission_id: requests.map(&:first) }, dispatch_group: requests.map(&:last))
      members = ready.order(:ai_audio_job_id, :position)
        .pluck("ai_audio_jobs.ai_audio_submission_id", "ai_audio_transcription_batches.dispatch_group", "ai_audio_transcription_batches.id")
        .group_by { |submission_id, group, _| [ submission_id, group ] }.transform_values { |rows| rows.map(&:last) }
      locked = ready.where(id: members.values_at(*requests).compact.flatten)
        .lock("FOR UPDATE OF ai_audio_transcription_batches SKIP LOCKED")
        .includes(:ai_audio_transcription_request, ai_audio_job: [ :organization, { organization_membership: :user } ]).index_by(&:id)
      requests.flat_map do |request|
        batches = members.fetch(request, []).map { |id| locked[id] }
        batches.all? ? batches : []
      end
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
            attempts = batch.attempts + 1, claimed_at = $1, updated_at = $1, permitted_at = NULL,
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
          audio_ms: batch.duration_ms, retry_count: [ attempts - 1, 0 ].max, quota_wait_ms: waited, expired_lease: expired_lease(batch) }.compact
        Rails.logger.info({ event: "audio_batch.claimed", organization_id: job.organization_id, audio_job_id: job.id, **details }.to_json)
        { organization_id: job.organization_id, actor_user_id: job.organization_membership.user_id, audio_job_id: job.id,
          event: "claimed", operation: "transcription", details: details, created_at: now }
      end
      AiAuditEvent.insert_all!(events)
      batches.map do |batch|
        job = batch.ai_audio_job
        { id: batch.id, job_id: job.id, organization_id: job.organization_id, membership_id: job.organization_membership_id,
          lease_token: tokens.fetch(batch.id), duration_ms: batch.duration_ms, attempt: rows.fetch(batch.id).first,
          audio_speed: job.audio_speed, maximum_pause_ms: job.maximum_pause_ms, source_path: inputs.fetch(batch.id), exclusive: batch.exclusive, parts: batch.parts,
          submission_id: (job.ai_audio_submission_id if batch.dispatch_group), dispatch_group: batch.dispatch_group,
          saved_response: TranscriptionRequests.saved_response(batch) }.compact
      end
    end

    # How far the lease that expired had gone: the provider had answered (the
    # batch is leased again with that answer and nothing is sent), Ruby had
    # permitted the request (no answer was saved), or neither.
    def expired_lease(batch)
      return unless batch.state == "running"
      return "answered" if batch.ai_audio_transcription_request_id
      return "permitted" if batch.permitted_at

      "leased"
    end

    # The source file of each batch, or nil for a batch that may not run.
    # A batch is read from the job's original recording, as split: the file
    # must still be the version the split read.
    def inputs_for_all(batches)
      paths = {}
      batches.to_h do |batch|
        job = batch.ai_audio_job
        [ batch.id, paths.fetch(job.id) { paths[job.id] = source_path(job) } ]
      end
    end

    def source_path(job)
      return unless eligible?(job)

      item = job.organization.drive_items.active.find_by(id: job.source_id)
      return unless item && job.source_sha256.present? && item.file_hash == job.source_sha256

      AudioSource.source_path!(item)
    rescue AudioSource::Unsupported, AudioSource::TooLarge
      nil
    end

    # Returns the claim payload, or nil when the batch was finished instead.
    def lease!(batch, now)
      if batch.attempts >= MAX_ATTEMPTS
        finish_failure!(batch, "lease_expired", retryable: true)
        return
      end
      path = source_path(batch.ai_audio_job)
      unless path
        finish_failure!(batch, "source_unavailable", retryable: false)
        return
      end

      waited = batch.quota_wait_started_at ? ((now - batch.quota_wait_started_at) * 1000).round : 0
      batch.update!(state: "running", lease_token: SecureRandom.uuid, lease_expires_at: LEASE.from_now,
        attempts: batch.attempts + 1, quota_wait_ms: batch.quota_wait_ms + waited, quota_wait_started_at: nil,
        claimed_at: now, permitted_at: nil)
      { id: batch.id, job_id: batch.ai_audio_job_id, organization_id: batch.ai_audio_job.organization_id,
        lease_token: batch.lease_token, duration_ms: batch.duration_ms, attempt: batch.attempts, audio_speed: batch.ai_audio_job.audio_speed,
        maximum_pause_ms: batch.ai_audio_job.maximum_pause_ms,
        source_path: path, exclusive: batch.exclusive, parts: batch.parts, saved_response: TranscriptionRequests.saved_response(batch) }.compact
    end

    # Go planned the batch again in smaller requests (the Gateway refused its
    # size). The new requests must carry exactly the same source ranges.
    def replace!(batch, replacement, maximum, now, attempts:, **details)
      segments = batch.ai_audio_job.ai_audio_segments.where(id: batch.segment_ids).to_a
      first, *remaining = self.class.plan!(replacement, segments, maximum_pause_ms: batch.ai_audio_job.maximum_pause_ms)
      raise InvalidResult unless first && self.class.source_ranges([ first, *remaining ].flat_map { |plan| plan[:parts] }) == self.class.source_ranges(batch.parts)

      previous_retry_count = [ batch.attempts - 1, 0 ].max
      batch.update!(**first, state: "queued", available_at: now, lease_token: nil, lease_expires_at: nil,
        attempts: attempts)
      collection = batch.ai_audio_job.ai_audio_transcription_batches
      position = collection.maximum(:position)
      group = SubmissionPlan.next_group(batch.ai_audio_job.ai_audio_submission) if batch.dispatch_group && remaining.any?
      remaining.each_with_index do |plan, index|
        collection.create!(**plan, position: position + index + 1, available_at: now, dispatch_group: group && group + index)
      end
      audit(batch, "repacked", maximum_audio_ms: maximum, retry_count: previous_retry_count, **details)
    end

    # planned: 一括処理の、計画が決まったバッチ。それ以外は従来の時間窓でまとめるバッチで、計画を待っている
    # 一括処理のバッチはどちらにも含めない（先に送ると、残りの録音とまとめられず要求が増える）。
    def ready_batches(now, planned: false)
      relation = AiAudioTranscriptionBatch.available(now).joins(:ai_audio_job)
        .where(ai_audio_jobs: { cloud_transcription_provider: "gemini_transcribe" })
        .where("ai_audio_jobs.state = 'completed' OR (ai_audio_jobs.state = 'running' AND ai_audio_jobs.material_phase = 'transcribing')")
      relation = if planned
        # 組の一部がまだ送られているか、結果を1つずつ保存している途中なら、残りがそろうまで待つ。
        relation.where.not(dispatch_group: nil).where(<<~SQL, now: now)
          NOT EXISTS (
            SELECT 1 FROM ai_audio_transcription_batches AS sibling
            JOIN ai_audio_jobs AS sibling_job ON sibling_job.id = sibling.ai_audio_job_id
            WHERE sibling_job.ai_audio_submission_id = ai_audio_jobs.ai_audio_submission_id
              AND sibling.dispatch_group = ai_audio_transcription_batches.dispatch_group
              AND sibling.state = 'running' AND sibling.lease_expires_at > :now
          )
        SQL
      else
        relation.where(dispatch_group: nil).merge(AiAudioJob.processed_by("drive"))
      end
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
      job.batch_transcription? && job.transcribable? &&
        job.organization_membership.organization_id == job.organization_id &&
        AnalysisAccess.allowed?(job.organization_membership, "transcription") &&
        ProcessingOptions.permits?(job, "transcription") &&
        !%w[interrupted ended].include?(job.browser_run_state)
    end

    def segment_ids(batch)
      batch.segment_ids
    end

    def analyses_for(batch)
      AiAudioAnalysis.where(ai_audio_segment_id: batch.ai_audio_job.ai_audio_segments.where(id: segment_ids(batch)).select(:id)).to_a
    end

    # Results are saved only while the job may still run and the recording
    # is the version that was sent. The file itself is not read again.
    def verify_sources!(batch)
      job = batch.ai_audio_job
      item = job.organization.drive_items.active.find_by(id: job.source_id)
      raise Unavailable unless eligible?(job) && item && job.source_sha256.present? && item.file_hash == job.source_sha256
    end

    def with_lease(id, token, lock_submission: false, lock_job: false, allow_completed: false)
      batch = AiAudioTranscriptionBatch.find(id)
      AiAudioTranscriptionBatch.transaction do
        SubmissionPlan.lock!(batch.ai_audio_job.ai_audio_submission) if lock_submission && batch.dispatch_group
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

    # What the batch's request returned, besides its words: how the request
    # lay on the source (timeline), and what the provider and the worker
    # said of it. A request that was sent once more alone keeps the answer
    # it replaced (superseded).
    def validate_results!(batch, payload)
      quiet, no_speech, timeline, request_ms = payload.values_at("quiet", "no_speech", "timeline", "request_ms")
      words = payload["words"]
      unless [ quiet, no_speech ].all? { |flag| flag.nil? || flag == true || flag == false } && words.is_a?(Array) &&
          ((quiet != true && no_speech != true) || words.none? { |word| word.is_a?(Hash) && word["text"].to_s.strip.present? }) &&
          request_ms.is_a?(Integer) && request_ms >= 0 && timeline.is_a?(Array) && timeline.size <= batch.parts.size &&
          timeline.all? { |segment| segment.is_a?(Hash) && segment.values_at(*TIMELINE_KEYS).all?(Integer) } &&
          [ nil, "provider", "gateway" ].include?(payload["provider_times"])
        raise InvalidResult
      end

      model = AnalysisWorker.model_name(payload["model"])
      { "timeline" => timeline.map { |segment| segment.slice(*TIMELINE_KEYS) }, "request_ms" => request_ms,
        "quiet" => quiet == true, "no_speech" => no_speech == true, "provider_times" => payload["provider_times"] || "provider",
        "model" => model, "superseded" => superseded(payload), "recovery" => TranscriptRecovery.batch(payload["recovery"]) }.compact
    end

    TIMELINE_KEYS = %w[sent_start_ms sent_end_ms source_start_ms source_end_ms].freeze

    # The answer to a shared request that could not be given to one
    # recording safely, kept as received when the batch was sent alone.
    def superseded(payload)
      value = payload["superseded"]
      return [] unless value.is_a?(Hash)

      words = %w[words unplaced].to_h do |key|
        list = value[key]
        [ key, list.is_a?(Array) ? list.select { |word| word.is_a?(Hash) && word["text"].is_a?(String) }.first(TranscriptWords::MAX_WORDS) : [] ]
      end
      request = value["gateway_request_id"]
      [ { "gateway_request_id" => (request if request.is_a?(String) && request.match?(/\A[0-9a-f-]{36}\z/i)), **words }.compact ]
    end

    def keep_superseded!(batch, payload)
      kept = superseded(payload)
      exclusive = payload["exclusive"] == true
      return if kept.empty? && !exclusive

      results = batch.results || {}
      batch.update!(results: results.merge("superseded" => Array(results["superseded"]) + kept), exclusive: batch.exclusive || exclusive)
    end

    # A material's text is made from the words of the recording once every
    # request that carried part of it has answered.
    def save_segment!(analysis, related)
      return if analysis.transcription_state == "succeeded"

      id = analysis.ai_audio_segment_id
      required = related.select { |batch| batch.segment_ids.include?(id) }
      unless required.all? { |batch| batch.state == "completed" }
        # 素材の一部を運んだ別の要求が先に失敗し、残りの要求もすべて終わった。素材は失敗のままなので、
        # 後の要求のために取った予約を残さない。
        if analysis.transcription_state == "failed" && required.none? { |batch| UNFINISHED_STATES.include?(batch.state) }
          batch_reservations(analysis).update_all(state: "unknown")
        end
        return
      end

      words = TranscriptWords.display_words(analysis.ai_audio_segment).to_a
      model = required.filter_map { |batch| batch.results&.fetch("model", nil) }.uniq.join(",").presence
      analysis.update!(transcription_state: "succeeded", transcription: TranscriptWords.text(words), transcription_model: model,
        language: words.filter_map(&:language).first, transcription_segments: nil,
        text_model_transcription: nil, transcribed_at: Time.current, error_code: nil)
      batch_reservations(analysis).update_all({ state: "consumed", model: model }.compact)
      SegmentAnalyses.new.enqueue_requested_summary!(analysis)
    end

    def batch_reservations(analysis)
      analysis.ai_audio_analysis_usages.where(operation: "transcription", state: "reserved").where.not(model: UsageBudget::TRANSCRIPTION_MODEL)
    end

    # システム起因ではない失敗。素材にも理由を残し、一括処理の回数の返還（SubmissionQuota）で区別する。
    TENANT_FAILURES = %w[source_unavailable analysis_limit].freeze

    # 予約は unknown にして送信の実績を残す。テナントの利用量には数えない（AiAudioAnalysisUsage.counted）。
    def finish_failure!(batch, reason, retryable:, **details)
      settled = { state: "unknown" }
      settled[:refund_on_failure] = false if withdrawn_after_dispatch?(batch, reason)
      batch.update!(state: "failed", retryable: retryable, lease_token: nil, lease_expires_at: nil)
      analyses_for(batch).each do |analysis|
        analysis.with_lock do
          next if analysis.transcription_state == "succeeded"

          analysis.update!(transcription_state: "failed", error_code: TENANT_FAILURES.include?(reason) ? reason : "analysis_failed")
          batch_reservations(analysis).update_all(settled)
        end
      end
      audit(batch, "failed", reason: reason, retryable: retryable, **details)
      AudioMetrics.transcription_finished!(batch.ai_audio_job)
    end

    # 送信を許可した後、結果を保存できないまま貸し出しが切れ、元音声が利用者に取り下げられていた。
    # Worker が失敗を報告したバッチは、報告の時点で貸し出しが有効で、別の理由（reason）を持つ。
    def withdrawn_after_dispatch?(batch, reason)
      return false unless batch.state == "running" && batch.permitted_at && %w[source_unavailable lease_expired].include?(reason)

      job = batch.ai_audio_job
      AudioSource.withdrawn?(job.organization, job.source_id, job.source_sha256)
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
      # 答えを保存しない失敗（提供元の 4xx・5xx、応答なし）では、送受信の時刻がほかに残らない。
      TranscriptionRequests.exchange(payload["exchange"]).slice("provider_request_id", "sent_at", "responded_at", "validation")
        .each { |key, value| details[key.to_sym] = value }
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
