module FeatureFlags
  class Evaluator
    def initialize(organization:)
      @organization = organization
    end

    def enabled?(*keys)
      return false if keys.empty?

      states = snapshot(keys)
      keys.all? { |key| states.fetch(key.to_s, false) }
    end

    def snapshot(keys = nil)
      flags = FeatureFlag.all
      flags = flags.where(key: keys.map(&:to_s)) if keys
      overrides = @organization.organization_feature_flags
        .select(:feature_flag_id, :enabled)
        .where(feature_flag_id: flags.select(:id))
      # 1 SQLで評価するため、緊急停止と組織設定を同じDBスナップショットで読む。
      flags.joins("LEFT JOIN (#{overrides.to_sql}) flag_overrides ON flag_overrides.feature_flag_id = feature_flags.id")
        .pluck(:key, :default_enabled, :emergency_disabled, "flag_overrides.enabled")
        .to_h do |key, default, stopped, override|
          [ key, !stopped && (override.nil? ? default : override) ]
        end
    end
  end
end
