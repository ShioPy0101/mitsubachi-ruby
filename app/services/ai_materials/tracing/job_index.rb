module AiMaterials
  module Tracing
    # 音声ジョブ（1つの元音声の処理）の一覧（システム管理者用）。絞り込みと頁分けは DB で行う。
    class JobIndex
      class Invalid < StandardError; end

      OUTCOMES = %w[active preparing processing interrupted completed failed].freeze
      SORTS = { "started" => "ai_audio_jobs.id DESC", "oldest" => "ai_audio_jobs.id ASC" }.freeze
      # 処理が進んだことを示すイベント。終わったジョブでは、その最後の1件が終了の時刻になる。
      PROGRESS_EVENTS = %w[completed failed saved audio_metrics interrupted usage_rejected quota_wait_cancelled].freeze

      # @param filters [Hash] audio_job_id・submission_id・batch_id・request_id・gateway_request_id・organization_id・
      #   source_name・processing_mode・model・outcome・from・to・sort
      def initialize(filters = {})
        @filters = filters.to_h.symbolize_keys.transform_values(&:presence).compact
      end

      def scope
        jobs = AiAudioJob.all
        jobs = jobs.where(id: id(:audio_job_id)) if @filters[:audio_job_id]
        jobs = jobs.where(submission_id: uuid(:submission_id)) if @filters[:submission_id]
        jobs = jobs.where(organization_id: id(:organization_id)) if @filters[:organization_id]
        jobs = jobs.where(id: AiAudioTranscriptionBatch.where(id: id(:batch_id)).select(:ai_audio_job_id)) if @filters[:batch_id]
        jobs = jobs.where(id: request_jobs) if @filters[:request_id]
        jobs = jobs.where(id: gateway_jobs) if @filters[:gateway_request_id]
        jobs = jobs.processed_by(choice(:processing_mode, AiUsagePolicy::PROCESSING_MODES)) if @filters[:processing_mode]
        jobs = jobs.where(id: AiAuditEvent.where("COALESCE(outline, details) ->> 'model' = ?", @filters[:model].to_s).select(:audio_job_id)) if @filters[:model]
        jobs = jobs.where("ai_audio_jobs.created_at >= ?", time(:from)) if @filters[:from]
        jobs = jobs.where("ai_audio_jobs.created_at < ?", time(:to)) if @filters[:to]
        if @filters[:source_name]
          jobs = jobs.joins(:source).where("drive_items.name ILIKE ?", "%#{ApplicationRecord.sanitize_sql_like(@filters[:source_name].to_s)}%")
        end
        jobs = with_outcome(jobs) if @filters[:outcome]
        jobs.order(Arel.sql(SORTS.fetch(@filters[:sort] || "started") { raise Invalid }))
      end

      # @param jobs [ActiveRecord::Relation] 頁に切り出した scope
      def self.rows(jobs)
        jobs = jobs.includes(:organization, :source, :ai_audio_submission, organization_membership: :user)
          .select("ai_audio_jobs.*", Arel.sql(SubmissionProgress.outcome_sql).as("outcome")).to_a
        finished = finished_at(jobs)
        segments = AiAudioSegment.where(ai_audio_job_id: jobs.map(&:id)).group(:ai_audio_job_id).count
        reviews = review_errors(jobs)
        jobs.map do |job|
          user = job.organization_membership.user
          ended = finished[job.id] unless %w[preparing processing].include?(job["outcome"])
          { id: job.id, outcome: job["outcome"], processing_mode: job.processing_mode, submission_id: job.submission_id,
            organization: { id: job.organization_id, name: job.organization.name },
            user: { id: user.id, name: user.display_name, email: user.email },
            source: { id: job.source_id, name: job.source.filename, deleted: job.source.deleted_at.present? },
            started_at: job.created_at.utc.iso8601, finished_at: ended&.utc&.iso8601,
            elapsed_ms: (((ended - job.created_at) * 1000).round if ended),
            source_duration_ms: job.source_duration_ms, segment_count: segments.fetch(job.id, 0),
            error_code: job.error_code || reviews[job.id] }
        end
      end

      def self.finished_at(jobs)
        AiAuditEvent.where(audio_job_id: jobs.map(&:id), event: PROGRESS_EVENTS).group(:audio_job_id).maximum(:created_at)
      end

      def self.review_errors(jobs)
        return {} if jobs.empty? || !CollectionReview.available?

        connection = ApplicationRecord.connection
        connection.select_rows(<<~SQL, "AI review errors", [ "{#{jobs.map(&:id).join(',')}}" ]).to_h
          SELECT audio_job_id, error_code FROM #{CollectionReview::TABLE}
          WHERE audio_job_id = ANY($1::bigint[]) AND error_code IS NOT NULL
        SQL
      end

      private

      def with_outcome(jobs)
        outcome = choice(:outcome, OUTCOMES)
        jobs.where(Arel.sql(SubmissionProgress.outcome_sql).in(outcome == "active" ? %w[preparing processing] : [ outcome ]))
      end

      # 要求が運んだ録音のジョブ。Gateway の要求IDは、まとめて送ったどのジョブのイベントにも残る。
      def request_jobs
        row = RequestIndex.new(request_id: @filters[:request_id]).page(number: 1, per_page: 1).first.first
        return [] unless row

        RequestReport.new([ row ]).summary(row)[:jobs].map { |job| job[:id] }
      rescue RequestIndex::Invalid
        raise Invalid
      end

      def gateway_jobs
        gateway = uuid(:gateway_request_id)
        batches = AiAudioTranscriptionRequest.where(gateway_request_id: gateway).pluck(:batch_ids).flatten
        AiAuditEvent.where(gateway_request_id: gateway).pluck(:audio_job_id) + AiAudioTranscriptionBatch.where(id: batches).pluck(:ai_audio_job_id)
      end

      def id(name)
        value = Integer(@filters[name].to_s, 10, exception: false)
        raise Invalid unless value&.between?(1, RequestIndex::MAX_ID)

        value
      end

      def uuid(name)
        @filters[name].to_s.match?(RequestIndex::UUID) ? @filters[name].to_s.downcase : raise(Invalid)
      end

      def choice(name, values)
        values.include?(@filters[name]) ? @filters[name] : raise(Invalid)
      end

      def time(name)
        Time.iso8601(@filters[name].to_s)
      rescue ArgumentError
        raise Invalid
      end
    end
  end
end
