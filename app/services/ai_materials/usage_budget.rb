module AiMaterials
  class UsageBudget
    ACCOUNTED_STATES = %w[reserved consumed unknown].freeze
    TRANSCRIPTION_MODEL = "@cf/openai/whisper-large-v3-turbo"
    SUMMARY_MODEL = "gemini-3.1-flash-lite"
    CLOUD_CHUNK_MS = 55_000
    # Gateway precharges each attempt. At most six Agent requests use up to
    # 173,304 micro-USD each. The worker settles the reservation after success.
    SUMMARY_RESERVATION_MICRO_USD = 1_040_000
    # Defaults allow an organization the most the Gemini free tier can serve
    # in a day, so the allocation never stops work the provider would accept.
    # The Gateway still admits every request against the real shared quota.
    #   summary: gemini-3.1-flash-lite, 200 requests a day (RPD).
    #   audio: gemini-transcribe-1, 300 requests a day of at most one batch
    #   each (3,599,000 ms, about 90k tokens, within 100k TPM): RPD binds.
    # Months use 31 days. An organization administrator can set lower values.
    FREE_TIER_SUMMARY_REQUESTS_PER_DAY = 200
    FREE_TIER_TRANSCRIPTION_REQUESTS_PER_DAY = 300
    LIMIT_DEFAULTS = {
      cloud_audio_daily_ms: FREE_TIER_TRANSCRIPTION_REQUESTS_PER_DAY * TranscriptionBatchPlan::MAXIMUM_MS,
      cloud_audio_monthly_ms: FREE_TIER_TRANSCRIPTION_REQUESTS_PER_DAY * TranscriptionBatchPlan::MAXIMUM_MS * 31,
      summary_daily_requests: FREE_TIER_SUMMARY_REQUESTS_PER_DAY,
      summary_monthly_requests: FREE_TIER_SUMMARY_REQUESTS_PER_DAY * 31
    }.freeze

    # 音声時間はWeb APIのJSONで正確に扱える整数、回数はPostgreSQLのintegerの範囲に収める。
    MAXIMUMS = {
      "cloud_audio_daily_ms" => (2**53 - 1), "cloud_audio_monthly_ms" => (2**53 - 1),
      "summary_daily_requests" => (2**31 - 1), "summary_monthly_requests" => (2**31 - 1)
    }.freeze

    # The organization's allocation for a period is used up. When the
    # request fits in an allocation that is not zero, it recovers when the
    # period ends (UTC, as counted): the work waits instead of failing. A
    # zero allocation (switched off by an administrator) or a request larger
    # than the whole allocation never recovers.
    class Limit < StandardError
      attr_reader :details, :recovers_at

      def initialize(scope:, period:, attribute:, maximum:, used:, requested:, recovers_at: nil)
        super("analysis_limit")
        @recovers_at = recovers_at
        @details = {
          limit_scope: scope, limit_period: period, limit_unit: attribute,
          limit_maximum: maximum, limit_used: used, limit_requested: requested
        }
        @details[:limit_recovers_at] = recovers_at.utc.iso8601 if recovers_at
      end

      def recoverable?
        !recovers_at.nil?
      end
    end

    PERIOD_ENDS = {
      daily: ->(now) { now.beginning_of_day + 1.day },
      monthly: ->(now) { now.beginning_of_month.next_month }
    }.freeze
    class InvalidLimit < StandardError; end

    def self.settings_input(raw)
      return {} if raw.nil?
      settings = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
      raise InvalidLimit unless settings.is_a?(Hash)

      settings = settings.stringify_keys
      unless settings.all? { |key, value| MAXIMUMS.key?(key) &&
          (value.nil? || (value.is_a?(Integer) && value.between?(0, MAXIMUMS.fetch(key)))) }
        raise InvalidLimit
      end
      settings
    end

    def self.limits(settings)
      LIMIT_DEFAULTS.to_h do |key, default|
        [ key.to_s, settings&.public_send(key) || default ]
      end
    end

    def reserve!(analysis, operation)
      lock_accounting!
      charge = estimate(analysis, operation)
      check_limits!(analysis, operation, charge, Time.current.utc)
      job = analysis.ai_audio_segment.ai_audio_job
      analysis.ai_audio_analysis_usages.create!(
        **charge, operation: operation, state: "reserved",
        organization: job.organization, organization_membership: job.organization_membership
      )
    end

    # Callers hold the analysis lock. Later chunks keep the period of the
    # first admission even if a single logical attempt crosses midnight.
    def admit!(usage)
      return if usage.admitted_at?

      lock_accounting!
      now = Time.current.utc
      if usage.created_at.utc.to_date != now.to_date
        charge = usage.attributes.symbolize_keys
        check_limits!(usage.ai_audio_analysis, usage.operation, charge, now, exclude_id: usage.id)
      end
      usage.update!(admitted_at: now)
    end

    # Admits several groups of analyses under one accounting lock, reading
    # each organization's use once. A group (the analyses one request needs)
    # is admitted whole or refused whole. Analyses without a reservation get
    # one; reservations not yet admitted are admitted. Returns the refusals
    # by group key. Each group: { key:, job:, analyses:, reserved: }.
    def admit_groups!(groups, operation)
      return {} if groups.empty?

      lock_accounting!
      now = Time.current.utc
      attribute = operation == "transcription" ? :audio_ms : :request_count
      prefix, suffix = operation == "transcription" ? [ "cloud_audio", "ms" ] : [ "summary", "requests" ]
      refusals = {}
      created = []
      admitted = []
      groups.group_by { |group| group.fetch(:job).organization_id }.each_value do |list|
        organization = list.first.fetch(:job).organization
        limits = self.class.limits(organization.ai_material_tenant_setting)
        accounted = AiAudioAnalysisUsage.where(state: ACCOUNTED_STATES, organization: organization, operation: operation)
        periods = { daily: now.beginning_of_day, monthly: now.beginning_of_month }
        used = periods.transform_values { |start| accounted.where("COALESCE(admitted_at, created_at) >= ?", start).sum(attribute) }
        list.each do |group|
          reserved = group.fetch(:reserved).reject(&:admitted_at?)
          reserved_ids = group.fetch(:reserved).map(&:ai_audio_analysis_id)
          charges = group.fetch(:analyses).reject { |analysis| reserved_ids.include?(analysis.id) }
            .map { |analysis| [ analysis, estimate(analysis, operation) ] }
          # A reservation from an earlier day counts again in the period it is admitted.
          requested = charges.sum { |_, charge| charge.fetch(attribute) } +
            reserved.sum { |usage| usage.created_at.utc.to_date == now.to_date ? 0 : usage.public_send(attribute) }
          limit = refusal(used, periods.keys.index_with { |key| limits.fetch("#{prefix}_#{key}_#{suffix}") }, requested, attribute, now)
          if limit
            refusals[group.fetch(:key)] = limit
            next
          end

          used.transform_values! { |value| value + requested }
          job = group.fetch(:job)
          charges.each do |analysis, charge|
            created << charge.merge(ai_audio_analysis_id: analysis.id, operation: operation, state: "reserved",
              organization_id: job.organization_id, organization_membership_id: job.organization_membership_id,
              admitted_at: now, created_at: now, updated_at: now)
          end
          admitted.concat(reserved.map(&:id))
        end
      end
      AiAudioAnalysisUsage.insert_all!(created) if created.any?
      AiAudioAnalysisUsage.where(id: admitted).update_all(admitted_at: now, updated_at: now) if admitted.any?
      refusals
    end

    def self.cloud_cost(duration)
      (duration * 520).fdiv(60_000).ceil
    end

    def self.neurons(duration)
      (duration * 4_663).fdiv(6_000_000).ceil
    end

    private

    def lock_accounting!
      # The caller's transaction holds this lock until the reservation update commits.
      AiAudioAnalysisUsage.connection.execute("SELECT pg_advisory_xact_lock(1734026881)")
    end

    def check_limits!(analysis, operation, charge, now, exclude_id: nil)
      job = analysis.ai_audio_segment.ai_audio_job
      usage = AiAudioAnalysisUsage.where(state: ACCOUNTED_STATES)
      usage = usage.where.not(id: exclude_id) if exclude_id
      month = usage.where("COALESCE(admitted_at, created_at) >= ?", now.beginning_of_month)
      day = usage.where("COALESCE(admitted_at, created_at) >= ?", now.beginning_of_day)
      # 組織ごとの配分だけを確認する。外部APIの利用枠（Workers AIのNeuron、GeminiのRPM・RPDなど）は
      # Gatewayが送信直前に確保し、金額による上限は持たない。

      attribute = operation == "transcription" ? :audio_ms : :request_count
      prefix, suffix = operation == "transcription" ? [ "cloud_audio", "ms" ] : [ "summary", "requests" ]
      organization = job.organization
      organization_limits = self.class.limits(organization.ai_material_tenant_setting)
      windows = { daily: day, monthly: month }
      used = windows.to_h do |period, relation|
        [ period, relation.where(organization: organization, operation: operation).sum(attribute) ]
      end
      limits = windows.keys.index_with { |period| organization_limits.fetch("#{prefix}_#{period}_#{suffix}") }
      limit = refusal(used, limits, charge.fetch(attribute), attribute, now)
      raise limit if limit
    end

    # The refusal for a request, or nil when every period has room. It names
    # the first period that refuses and recovers when every refusing period
    # has ended, unless one of them can never admit the request.
    def refusal(used, limits, requested, attribute, now)
      refusing = limits.keys.select { |period| used.fetch(period) + requested > limits.fetch(period) }
      return if refusing.empty?

      recoverable = refusing.all? { |period| limits.fetch(period).positive? && requested <= limits.fetch(period) }
      period = refusing.first
      Limit.new(scope: :organization, period: period, attribute: attribute, maximum: limits.fetch(period),
        used: used.fetch(period), requested: requested,
        recovers_at: (refusing.map { |key| PERIOD_ENDS.fetch(key).call(now) }.max if recoverable))
    end

    def estimate(analysis, operation)
      if operation == "transcription"
        segment = analysis.ai_audio_segment
        if segment.ai_audio_job.batch_transcription?
          return { model: BatchTranscription::MODEL, audio_ms: segment.end_ms - segment.start_ms,
            request_count: 0, estimated_neurons: 0, estimated_cost_micro_usd: 0 }
        end
        # Include MP3 frame rounding and one chunk boundary per nominal window.
        duration = segment.end_ms - segment.start_ms
        requests = (duration + CLOUD_CHUNK_MS - 1) / CLOUD_CHUNK_MS
        predicted = duration + requests * 500
        {
          model: TRANSCRIPTION_MODEL, audio_ms: predicted, request_count: requests,
          estimated_neurons: self.class.neurons(predicted),
          estimated_cost_micro_usd: self.class.cloud_cost(predicted) + requests
        }
      else
        { model: SUMMARY_MODEL, audio_ms: 0, request_count: 1, estimated_cost_micro_usd: SUMMARY_RESERVATION_MICRO_USD }
      end
    end
  end
end
