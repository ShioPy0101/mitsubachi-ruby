module AiMaterials
  module Tracing
    # 1回の呼び出しの詳細（システム管理者用）。本文は含めず、段階ごとの保存の有無だけを返す（中身は RequestContent）。
    class RequestDetail
      RELATED = 50

      def initialize(row)
        @row = row
        @report = RequestReport.new([ row ])
      end

      def to_h
        { **@report.summary(@row), validation: validation, content: RequestContent.new(@row).availability, recovery: recovery,
          audio: audio, dispatch: dispatch, attempts: attempts, events: events }
      end

      private

      # Gateway がどの検査で採用しなかったか。記録を始める前の要求では nil。
      def validation
        return @report.facts(@row)["validation"] if @report.recorded_call?(@row) || !@report.last_call?(@row)

        @report.facts(@row)["validation"] || @report.events_for(@row).lazy.filter_map { |event| event["facts"]["validation"] }.first
      end

      # 異常反復の除去と、途中で終わった応答の扱い。反復した文は本文なので含めず、閲覧を記録する RequestContent で返す。
      def recovery
        return unless @row["source"] == "request"

        value = AiAudioTranscriptionRequest.where(id: @row["source_id"]).pick(:recovery)
        value&.merge("repetitions" => value["repetitions"].map { |item| item.except("pattern").merge("pattern_words" => item["pattern"].size) })
      end

      # 送った音声の構成。音声そのものは保存していない（本番の Worker は送った音声を残さない）。
      # 元音声のどこを送ったかは残っているので、元音声を同じ位置で聞けるように、範囲を対応づけて返す。
      def audio
        return unless @row["source"] == "request"

        request = AiAudioTranscriptionRequest.select(:id, :request_ms, :parts, :batch_ids, "jsonb_array_length(unplaced) AS unplaced_count").find(@row["source_id"])
        batches = @report.batches_for(@row).index_by(&:id)
        jobs = AiAudioJob.where(id: batches.values.map(&:ai_audio_job_id)).includes(:source).index_by(&:id)
        { stored: false, request_ms: request.request_ms, unplaced_count: request["unplaced_count"],
          batches: request.batch_ids.each_with_index.map do |id, index|
            batch = batches[id]
            job = batch && jobs[batch.ai_audio_job_id]
            parts = request.parts.select { |part| part["batch"] == index }
            # バッチは組み直しや、ジョブの削除で消えることがある。消えたものも、送った範囲は残す。
            { batch_id: id, audio_job_id: job&.id, source_id: job&.source_id, source_name: job&.source&.filename,
              source_deleted: job&.source&.deleted_at.present?, state: batch&.state, attempts: batch&.attempts,
              parts: parts.map { |part| part.except("batch") } }
          end }
      end

      # まとめて送った判断。1つの判断から複数の呼び出しが生まれることがあるので、呼び出しのIDとは別に示す。
      def dispatch
        facts = @report.events_for(@row).map { |event| event["facts"] }
        id = facts.filter_map { |fact| fact["dispatch_id"] || fact["decision_id"] }.first
        id && { id: id, size: facts.filter_map { |fact| fact["dispatch_size"] || fact["aggregate_size"] }.first }
      end

      # 同じ録音の、同じ種類・同じ段階の呼び出し。古い順なので、並びが試行の順になる。
      def attempts
        job_ids = @report.summary(@row)[:jobs].map { |job| job[:id] }
        return [] if job_ids.empty?

        rows = job_ids.first(5).flat_map { |id| RequestIndex.for_job(id, limit: RELATED) }.uniq { |row| row["key"] }
          .select { |row| row["operation"] == @row["operation"] && row["stage"] == @row["stage"] }
          .sort_by { |row| [ row["occurred_at"], row["source_id"], row["call_index"] ] }.first(RELATED)
        rows.map { |row| { key: row["key"], recorded_at: row["occurred_at"].utc.iso8601(3), model: row["model"], provider_status: row["provider_status"],
          verdict: row["verdict"], failure_code: row["failure_code"], current: row["key"] == @row["key"] } }
      end

      def events
        @report.events_for(@row).map do |event|
          { id: event.id, event: event.event, operation: event.operation, audio_job_id: event.audio_job_id, created_at: event.created_at.utc.iso8601(3),
            details: event["facts"].slice("stage", "reason", "failure_code", "failure_class", "provider_status", "gateway_status", "batch_id", "retry_count",
              "retry_after_seconds", "retry_delay_seconds", "retry_attempt", "saved_count", "input_tokens", "output_tokens", "computation") }
        end
      end
    end
  end
end
