module AiMaterials
  class UsageBudget
    ACCOUNTED_STATES = %w[reserved consumed unknown].freeze
    TRANSCRIPTION_MODEL = "@cf/openai/whisper-large-v3-turbo"
    SUMMARY_MODEL = "gemini-3.1-flash-lite"
    CLOUD_CHUNK_MS = 55_000
    MAX_MONTHLY_WORKERS_AI_COST = 6_000_000 # Micro-USD
    # Gateway precharges each attempt. At most six Agent requests use up to
    # 173,304 micro-USD each. The worker settles the reservation after success.
    SUMMARY_RESERVATION_MICRO_USD = 1_040_000
    LIMIT_DEFAULTS = {
      cloud_audio_daily_ms: 1.hour.in_milliseconds, cloud_audio_monthly_ms: 10.hours.in_milliseconds,
      summary_daily_requests: 80, summary_monthly_requests: 600
    }.freeze

    # 音声時間はWeb APIのJSONで正確に扱える整数、回数はPostgreSQLのintegerの範囲に収める。
    MAXIMUMS = {
      "cloud_audio_daily_ms" => (2**53 - 1), "cloud_audio_monthly_ms" => (2**53 - 1),
      "summary_daily_requests" => (2**31 - 1), "summary_monthly_requests" => (2**31 - 1)
    }.freeze

    class Limit < StandardError
      attr_reader :details

      def initialize(scope:, period:, attribute:, maximum:, used:, requested:)
        super("analysis_limit")
        @details = {
          limit_scope: scope, limit_period: period, limit_unit: attribute,
          limit_maximum: maximum, limit_used: used, limit_requested: requested
        }
      end
    end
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
      # 月額予算はWorkers AIの音声認識に限る。Geminiは下の回数上限とGatewayの上限で管理する。
      if operation == "transcription" && charge[:model] == TRANSCRIPTION_MODEL
        month_cap = Integer(ENV.fetch("MITSUBACHI_AI_MONTHLY_MICRO_USD", MAX_MONTHLY_WORKERS_AI_COST.to_s), exception: false) || MAX_MONTHLY_WORKERS_AI_COST
        reject_if_exceeds!(month.where(operation: "transcription", model: TRANSCRIPTION_MODEL), :estimated_cost_micro_usd, charge, month_cap,
          scope: :system, period: :monthly)
      end

      attribute = operation == "transcription" ? :audio_ms : :request_count
      prefix, suffix = operation == "transcription" ? [ "cloud_audio", "ms" ] : [ "summary", "requests" ]
      organization = job.organization
      organization_limits = self.class.limits(organization.ai_material_tenant_setting)
      windows = { daily: day, monthly: month }
      windows.each do |period, relation|
        matching = relation.where(organization: organization, operation: operation)
        limit = "#{prefix}_#{period}_#{suffix}"
        reject_if_exceeds!(matching, attribute, charge, organization_limits.fetch(limit),
          scope: :organization, period: period)
      end
    end

    def reject_if_exceeds!(usage, attribute, charge, limit, scope:, period:)
      used = usage.sum(attribute)
      requested = charge.fetch(attribute)
      return if used + requested <= limit

      raise Limit.new(scope: scope, period: period, attribute: attribute, maximum: limit, used: used, requested: requested)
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
