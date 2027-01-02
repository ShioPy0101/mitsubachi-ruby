module AiMaterials
  module Tracing
    # 1つの音声ジョブの経過（システム管理者用）。文字起こしの本文は含めず、別の要求（JobTranscripts）で返す。
    class JobTrace
      EVENTS = 300
      SEGMENTS = 200

      def initialize(job)
        @job = job
      end

      def to_h
        row = JobIndex.rows(AiAudioJob.where(id: @job.id)).first
        requests = RequestIndex.for_job(@job.id)
        {
          **row, output_folder: folder_json, destination_id: @job.destination_id,
          conditions: JobConditions.new(@job).to_h,
          stages: JobStages.new(@job, events: events, review: review).to_a,
          audio: audio, materials: materials, material_boundaries: material_boundaries, batches: batches,
          review: review&.slice("state", "error_code", "retry_count", "next_attempt_at", "updated_at"),
          events: events.last(EVENTS).map { |event| event_json(event) }, event_count: events.size,
          requests: RequestReport.new(requests).list
        }
      end

      # 本文を持つイベントは outline だけを読む。
      def events
        @events ||= AiAuditEvent.where(audio_job_id: @job.id).order(:id)
          .select(:id, :event, :operation, :analysis_id, :created_at, :gateway_request_id, :provider_calls,
            "COALESCE(outline, CASE WHEN provider_calls IS NULL THEN details - 'request' END, '{}'::jsonb) AS facts").to_a
      end

      private

      # 全体補正の行は Go の表。input・result は録音全体の本文を持つので読まない。
      def review
        return @review if defined?(@review)
        return @review = nil unless CollectionReview.available?

        connection = ApplicationRecord.connection
        row = connection.select_one(<<~SQL, "AI job review", [ @job.id ])
          SELECT state, error_code, to_jsonb(review) ->> 'retry_count' AS retry_count, to_jsonb(review) ->> 'next_attempt_at' AS next_attempt_at,
            to_jsonb(review) ->> 'updated_at' AS updated_at,
            COALESCE((to_jsonb(review) #>> '{stage_progress,text,complete}')::boolean, false) AS text_completed,
            to_jsonb(review) #> '{stage_progress,stations}' AS stations
          FROM #{CollectionReview::TABLE} AS review WHERE audio_job_id = $1
        SQL
        row["stations"] = JSON.parse(row["stations"]) if row && row["stations"].is_a?(String)
        row["stations"] = nil unless row.nil? || row["stations"].is_a?(Hash)
        @review = row
      end

      # 音声の長さ。分割の完了と、文字起こしがすべて終わったときの集計に記録された値だけを返す。
      def audio
        split = events.reverse.find { |event| event.event == "completed" && event.operation == "split" }&.[]("facts") || {}
        total = events.reverse.find { |event| event.event == "audio_metrics" }&.[]("facts") || {}
        keys = %w[material_kind source_duration_ms material_count material_ms recognition_count recognition_ms detection detect_ms encode_ms
          preprocessing_ms compression_stages pauses_removed_ms stationary_removed_ms total_reduction_percent]
        { source_duration_ms: @job.source_duration_ms }.stringify_keys.compact
          .merge(split.slice(*keys)).merge(total.slice(*keys, "gap_ms", "logical_input_ms", "sent_audio_ms", "send_attempts", "transcribe_ms", "transcription_prepare_ms"))
          .merge(published.slice("material_count", "material_ms", "encode_ms"))
      end

      # 分割の時点の素材の数と長さは候補のもの。文字起こしの後に作ったジョブでは、確定した素材の値で置き換える。
      def published
        events.reverse.find { |event| event.event == "completed" && event.operation == "material_publish" }&.[]("facts") || {}
      end

      # 無音で求めた候補から素材を確定するまでの判断。境界の本文は含めず、あることだけを伝える（本文は JobTranscripts）。
      # 候補を経ないジョブでは nil。boundary_review が nil なら、まだ判定していない。
      def material_boundaries
        return unless @job.material_phase

        review = @job.boundary_review || {}
        { phase: @job.material_phase, candidates: review["candidates"], segments: review["segments"], decision: review["decision"],
          decided_at: review["decided_at"], boundaries: review["boundaries"]&.map { |boundary| boundary.except("left", "right") } }
      end

      # 作った素材（命名のみでは、元ファイルの中の区間）。今の名前と状態を返し、別の組織へ移した素材は unavailable になる。
      def materials
        segments = @job.ai_audio_segments.order(:position).limit(SEGMENTS).includes(:drive_item, :ai_audio_analysis).to_a
        { total: @job.ai_audio_segments.count, naming_only: @job.naming_only?, data: segments.map { |segment| segment_json(segment) } }
      end

      def segment_json(segment)
        item = segment.drive_item
        state = if item.organization_id != @job.organization_id then "unavailable"
        elsif item.purged_at then "deleted"
        elsif item.deleted_at then "trashed"
        else "available"
        end
        analysis = segment.ai_audio_analysis
        { id: segment.id, position: segment.position, start_ms: segment.start_ms, end_ms: segment.end_ms, state: state,
          drive_item_id: (item.id unless state == "deleted"), name: (item.filename unless state == "deleted"),
          transcription_state: analysis&.transcription_state, summary_state: analysis&.summary_state, error_code: analysis&.error_code }
      end

      def batches
        @job.ai_audio_transcription_batches.order(:position)
          .pluck(:id, :position, :state, :attempts, :duration_ms, :segment_ids, :retryable, :available_at, :quota_wait_ms, :ai_audio_transcription_request_id)
          .map do |id, position, state, attempts, duration_ms, segment_ids, retryable, available_at, quota_wait_ms, request_id|
            { id: id, position: position, state: state, attempts: attempts, duration_ms: duration_ms, segment_count: segment_ids.size, retryable: retryable,
              next_attempt_at: (available_at.utc.iso8601 if %w[queued quota_waiting].include?(state)), quota_wait_ms: quota_wait_ms,
              request_key: request_id && "t#{request_id}" }
          end
      end

      def folder_json
        folder = @job.output_folder
        folder && { id: folder.id, name: folder.name, deleted: folder.deleted_at.present? }
      end

      # 経過に出す項目。値の一覧や設定の写しなど、ほかの欄に出すものは省く。
      FACTS = %w[stage reason failure_source failure_code failure_class provider_status gateway_status provider_rpc_status provider_block_reason model
        batch_id retry_count retry_attempt retry_delay_seconds retry_after_seconds retry_at segment_count saved_count input_tokens output_tokens
        sent_audio_ms request_audio_ms transcribe_ms computation dispatch_id dispatch_size decision_id validation cancelled_by stages segment_number attempt].freeze
      private_constant :FACTS

      def event_json(event)
        { id: event.id, event: event.event, operation: event.operation, analysis_id: event.analysis_id, created_at: event.created_at.utc.iso8601(3),
          gateway_request_id: event.gateway_request_id, details: event["facts"].slice(*FACTS) }
      end
    end
  end
end
