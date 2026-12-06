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
      membership: { cloud_audio_daily_ms: 20.minutes.in_milliseconds, cloud_audio_monthly_ms: 2.hours.in_milliseconds,
                    summary_daily_requests: 20, summary_monthly_requests: 200 },
      organization: { cloud_audio_daily_ms: 1.hour.in_milliseconds, cloud_audio_monthly_ms: 10.hours.in_milliseconds,
                      summary_daily_requests: 80, summary_monthly_requests: 600 }
    }.freeze

    class Limit < StandardError; end
    class InvalidLimit < StandardError; end

    def self.settings_input(raw, scope)
      return {} if raw.nil?
      raise InvalidLimit unless raw.respond_to?(:to_h)

      settings = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw.to_h
      maximums = LIMIT_DEFAULTS.fetch(scope).stringify_keys
      unless settings.all? { |key, value| maximums.key?(key) &&
          (value.nil? || (value.is_a?(Integer) && value.between?(0, maximums.fetch(key)))) }
        raise InvalidLimit
      end
      settings
    end

    def self.limits(scope, settings)
      LIMIT_DEFAULTS.fetch(scope).to_h do |key, upper|
        setting = settings&.public_send(key)
        [ key.to_s, [ setting || upper, upper ].min ]
      end
    end

    def self.snapshot(organization:, membership:)
      usage = AiAudioAnalysisUsage.where(organization: organization, state: ACCOUNTED_STATES)
      windows = { daily: Time.current.utc.beginning_of_day, monthly: Time.current.utc.beginning_of_month }
      windows.transform_values do |time|
        current = usage.where(created_at: time..)
        {
          organization: current.group(:operation).sum(:request_count),
          organization_audio_ms: current.sum(:audio_ms),
          membership: current.where(organization_membership: membership).group(:operation).sum(:request_count),
          membership_audio_ms: current.where(organization_membership: membership).sum(:audio_ms)
        }
      end
    end

    def reserve!(analysis, operation)
      # The enqueue transaction holds this lock through both the limit check and insert.
      AiAudioAnalysisUsage.connection.execute("SELECT pg_advisory_xact_lock(1734026881)")
      job = analysis.ai_audio_segment.ai_audio_job
      now = Time.current.utc
      charge = estimate(analysis, operation)
      usage = AiAudioAnalysisUsage.where(state: ACCOUNTED_STATES)
      month = usage.where(created_at: now.beginning_of_month..)
      day = usage.where(created_at: now.beginning_of_day..)
      # 月額予算はWorkers AIの音声認識に限る。Geminiは下の回数上限とGatewayの上限で管理する。
      if operation == "transcription"
        month_cap = Integer(ENV.fetch("MITSUBACHI_AI_MONTHLY_MICRO_USD", MAX_MONTHLY_WORKERS_AI_COST.to_s), exception: false) || MAX_MONTHLY_WORKERS_AI_COST
        reject_if_exceeds!(month.where(operation: "transcription"), :estimated_cost_micro_usd, charge, month_cap)
      end

      attribute = operation == "transcription" ? :audio_ms : :request_count
      prefix, suffix = operation == "transcription" ? [ "cloud_audio", "ms" ] : [ "summary", "requests" ]
      organization = job.organization
      membership = job.organization_membership
      windows = { daily: day, monthly: month }
      windows.each do |period, relation|
        matching = relation.where(organization: organization, operation: operation)
        limit = "#{prefix}_#{period}_#{suffix}"
        reject_if_exceeds!(matching, attribute, charge, self.class.limits(:organization, organization.ai_material_tenant_setting).fetch(limit))
        reject_if_exceeds!(matching.where(organization_membership: membership), attribute, charge,
          self.class.limits(:membership, membership.ai_material_membership_setting).fetch(limit))
      end
      analysis.ai_audio_analysis_usages.create!(
        **charge, operation: operation, state: "reserved",
        organization: organization, organization_membership: membership
      )
    end

    def self.cloud_cost(duration)
      (duration * 520).fdiv(60_000).ceil
    end

    def self.neurons(duration)
      (duration * 4_663).fdiv(6_000_000).ceil
    end

    private

    def reject_if_exceeds!(usage, attribute, charge, limit)
      raise Limit if usage.sum(attribute) + charge.fetch(attribute) > limit
    end

    def estimate(analysis, operation)
      if operation == "transcription"
        segment = analysis.ai_audio_segment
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
