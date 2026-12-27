module AiMaterials
  module Tracing
    # RequestIndex の行に、関わったジョブ・トークン数・Gateway のステータス・Mitsubachi での採用結果を付ける。
    #
    # 提供元の HTTP、提供元が本文で返した状態、Gateway の HTTP、Gateway の判定、Mitsubachi での採用、ジョブの結果は
    # それぞれ独立に起こるので、1つの成否にまとめない。記録の無いものは nil のまま返し、ほかの値から推測しない。
    class RequestReport
      # 一覧の1行に並べるジョブの数。全件は詳細で返す。
      JOBS_IN_LIST = 5
      # 採用の結果を示すイベント。
      SETTLED_EVENTS = %w[completed failed retry_scheduled stage_saved quota_wait quota_waiting usage_rejected].freeze

      # @param rows [Array<Hash>] RequestIndex の行。頁の分をまとめて渡し、行ごとの問い合わせを避ける
      def initialize(rows)
        @rows = rows
        load_batches
        load_events
        load_jobs
      end

      def list
        @rows.map { |row| summary(row, limit: JOBS_IN_LIST) }
      end

      # @param limit [Integer, nil] 並べるジョブの上限。nil ならすべて
      def summary(row, limit: nil)
        events = events_for(row)
        jobs = job_ids(row).filter_map { |id| @jobs[id] }
        organization = @organizations[row["organization_id"]]
        {
          key: row["key"], recorded_at: iso(row["occurred_at"]), operation: row["operation"], stage: row["stage"],
          provider: provider(row, events), model: row["model"] || detail(events, "model"),
          organization: organization && { id: organization.id, name: organization.name }, organization_id: row["organization_id"],
          gateway_request_id: row["gateway_request_id"], provider_request_id: row["provider_request_id"],
          sent_at: row["sent_at"], responded_at: row["responded_at"], **elapsed(row, events),
          input_tokens: tokens(row, events, "input_tokens"), output_tokens: tokens(row, events, "output_tokens"),
          statuses: {
            provider_http: row["provider_status"], provider_state: row["provider_state"],
            gateway_http: exchange(row)["gateway_status"] || detail(events, "gateway_status"),
            gateway_verdict: row["verdict"], failure_code: row["failure_code"] || detail(events, "failure_code"),
            failure_class: detail(events, "failure_class"), adoption: adoption(row, events)
          },
          job_count: jobs.size, jobs: (limit ? jobs.first(limit) : jobs).map { |job| job_json(job) }
        }
      end

      # 要求が運んだ文字起こしのバッチ。
      def batches_for(row)
        Array(row["batch_ids"]).filter_map { |id| @batches[id] }
      end

      def events_for(row)
        return [] unless row["gateway_request_id"]

        @events.fetch(row["gateway_request_id"], [])
      end

      def exchange(row)
        @exchanges.fetch(row["source_id"], nil).then { |value| row["source"] == "request" && value || {} }
      end

      private

      def load_batches
        ids = @rows.flat_map { |row| Array(row["batch_ids"]) }.uniq
        # results には語の一覧が入るので読まず、採用できなかった結果が残っているかだけを見る。
        @batches = ids.empty? ? {} : AiAudioTranscriptionBatch.where(id: ids)
          .select(:id, :ai_audio_job_id, :position, :state, :attempts, :parts, :duration_ms, :segment_ids, :retryable,
            :ai_audio_transcription_request_id, "COALESCE(results ? 'rejected_result', false) AS result_rejected").index_by(&:id)
        requests = @rows.select { |row| row["source"] == "request" }.map { |row| row["source_id"] }
        @exchanges = requests.empty? ? {} : AiAudioTranscriptionRequest.where(id: requests).pluck(:id, :exchange).to_h
      end

      # 本文を持つイベント（outline のある行）は details を読まずに outline だけを使う。
      def load_events
        ids = @rows.filter_map { |row| row["gateway_request_id"] }.uniq
        @events = ids.empty? ? {} : AiAuditEvent.where(gateway_request_id: ids).order(:id)
          .select(:id, :audio_job_id, :analysis_id, :event, :operation, :created_at, :gateway_request_id,
            "COALESCE(outline, CASE WHEN provider_calls IS NULL THEN details END, '{}'::jsonb) AS facts").group_by(&:gateway_request_id)
      end

      def load_jobs
        ids = @rows.flat_map { |row| job_ids(row) }.uniq
        @jobs = ids.empty? ? {} : AiAudioJob.where(id: ids).includes(:source)
          .select("ai_audio_jobs.*", Arel.sql(SubmissionProgress.outcome_sql).as("outcome")).index_by(&:id)
        @organizations = Organization.where(id: @rows.filter_map { |row| row["organization_id"] }.uniq).index_by(&:id)
      end

      def job_ids(row)
        [ row["audio_job_id"], *batches_for(row).map(&:ai_audio_job_id), *events_for(row).map(&:audio_job_id) ].compact.uniq
      end

      def job_json(job)
        { id: job.id, source_id: job.source_id, source_name: job.source.filename, outcome: job["outcome"] }
      end

      def detail(events, key)
        events.lazy.filter_map { |event| event["facts"][key] }.first
      end

      # まとめた要求の使用量は最初の1件にだけ記録される。数える側の都合で足さず、記録された値をそのまま出す。
      def tokens(row, events, key)
        exchange(row)[key] || detail(events, key)
      end

      def provider(row, events)
        source = detail(events, "failure_source")
        return source if %w[gemini workers_ai].include?(source)

        model = (row["model"] || detail(events, "model")).to_s
        return "gemini" if model.start_with?("gemini") || row["source"] == "post" || row["source"] == "request"

        "workers_ai" if model.start_with?("@cf/")
      end

      # 所要時間と、その値が何を測ったものか。提供元との送受信の時刻が無い過去の要求では、Worker が測った
      # Gateway 呼び出しの時間（通信と検証を含む）を使い、別の測り方であることを示す。
      def elapsed(row, events)
        sent, responded = [ row["sent_at"], row["responded_at"] ].map { |value| parse_time(value) }
        return { elapsed_ms: ((responded - sent) * 1000).round, elapsed_basis: "provider" } if sent && responded

        measured = detail(events, "transcribe_ms")
        { elapsed_ms: measured, elapsed_basis: ("gateway_call" if measured) }
      end

      # Mitsubachi が答えをどう扱ったか。
      #   saved … 結果として保存した、partly_saved … 一部の録音だけ、not_saved … 保存していない（使わなかった）、
      #   rejected … 受け取った結果を Rails が受け付けなかった、pending … 処理中。記録が無ければ nil
      def adoption(row, events)
        if row["source"] == "request"
          states = batches_for(row).map { |batch| batch_adoption(batch, row["source_id"]) }.uniq
          return if states.empty?

          return states.include?("saved") && states.size > 1 ? "partly_saved" : states.first
        end
        settled = events.select { |event| SETTLED_EVENTS.include?(event.event) }
        return if settled.empty?
        return "rejected" if settled.any? { |event| event["facts"]["failure_code"] == "save_failed" }

        saved = settled.map { |event| event.event == "completed" || (event.event == "stage_saved" && event["facts"]["saved_count"].to_i.positive?) ||
          (event.event == "stage_saved" && event["facts"]["stage"] == CollectionReviewBoard::STATION_STAGE && row["verdict"] == "answered") }
        saved.all? ? "saved" : saved.any? ? "partly_saved" : "not_saved"
      end

      def batch_adoption(batch, request_id)
        return "not_saved" unless batch.ai_audio_transcription_request_id == request_id
        return "saved" if batch.state == "completed"
        return "rejected" if batch["result_rejected"]

        batch.state == "failed" ? "not_saved" : "pending"
      end

      def parse_time(value)
        Time.iso8601(value) if value
      rescue ArgumentError
        nil
      end

      def iso(value)
        value&.utc&.iso8601(3)
      end
    end
  end
end
