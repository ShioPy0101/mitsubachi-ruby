# The latest provider quota report of the AI Gateway. The audio worker copies
# it once a minute into this Go-owned table; Rails only reads it. Limits are
# set per environment in the Gateway's deployment settings, not here.
class AiProviderQuotaStatus < ApplicationRecord
  self.table_name = "ai_provider_quota_status"

  STALE_AFTER = 3.minutes
  PROVIDERS = %w[gemini workers_ai].freeze
  LIMIT_KEYS = %w[rpm tpm rpd tpd concurrency].freeze
  USAGE_KEYS = %w[minute_requests minute_tokens day_requests day_tokens active].freeze
  # unavailable: the Gateway rests a model for a while after a provider 503.
  WAITING_REASONS = %w[provider unavailable rpd tpd neurons_per_day rpm tpm concurrency].freeze
  # Purposes whose models the Gateway picks in turn (text: correction and naming, decision: choosing station names).
  MODEL_POOLS = %w[text transcription decision].freeze

  def self.available?
    connection.data_source_exists?(table_name)
  end

  def self.current
    available? ? find_by(id: 1) : nil
  end

  def stale?(now = Time.current)
    updated_at < now - STALE_AFTER
  end

  # Only known fields reach the browser, whatever the stored report holds.
  def summary
    pools = Array(report["pools"]).first(50).filter_map do |pool|
      next unless pool.is_a?(Hash) && PROVIDERS.include?(pool["provider"])

      {
        provider: pool["provider"], quota_unit: text(pool["quota_unit"]), model: text(pool["model"]),
        model_pool: MODEL_POOLS.include?(pool["model_pool"]) ? pool["model_pool"] : nil,
        limits: integers(pool["limits"], LIMIT_KEYS), usage: integers(pool["usage"], USAGE_KEYS),
        day: text(pool["day"]), day_resets_at: time(pool["day_resets_at"]),
        waiting_reason: WAITING_REASONS.include?(pool["waiting_reason"]) ? pool["waiting_reason"] : nil,
        available_at: time(pool["available_at"])
      }
    end
    neurons = report["workers_ai_neurons"]
    {
      observed_at: time(report["observed_at"]) || observed_at.utc.iso8601, refreshed_at: updated_at.utc.iso8601,
      stale: stale?, pools: pools,
      workers_ai_neurons: neurons.is_a?(Hash) ? integers(neurons, %w[limit used]).merge(resets_at: time(neurons["resets_at"])) : nil
    }
  end

  private

  def text(value)
    value.is_a?(String) && value.length <= 100 ? value : nil
  end

  def integers(value, keys)
    return {} unless value.is_a?(Hash)

    value.slice(*keys).select { |_, number| number.is_a?(Integer) && number >= 0 }
  end

  def time(value)
    Time.iso8601(value).utc.iso8601 if value.is_a?(String)
  rescue ArgumentError
    nil
  end
end
