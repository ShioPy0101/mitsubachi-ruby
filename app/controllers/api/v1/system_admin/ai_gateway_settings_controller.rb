class Api::V1::SystemAdmin::AiGatewaySettingsController < Api::V1::SystemAdmin::BaseController
  before_action :load_settings

  def show
    response.headers["Cache-Control"] = "private, no-store"
    render json: { data: settings_json.merge(development_gateway: ENV["MITSUBACHI_RUNTIME_ROOT"].present?) }
  end

  def update
    changes = {}
    permitted_limits.each do |key, maximum|
      next unless request.request_parameters.key?(key)

      value = request.request_parameters[key]
      unless (value.nil? && key != "request_limit") || (value.is_a?(Integer) && value.between?(key == "request_limit" ? 0 : 1, maximum))
        return render json: { error: { code: "invalid_settings", message: "Gatewayの上限値を確認してください" } },
          status: :unprocessable_content
      end
      changes[key] = value
    end
    return render json: { error: { code: "invalid_settings", message: "設定項目がありません" } }, status: :unprocessable_content if changes.empty?

    @settings.with_lock do
      changed = changes.each_with_object({}) do |(key, value), diff|
        before = @settings.attributes.fetch(key)
        diff[key] = [ before, value ] if before != value
      end
      unless changed.empty?
        @settings.update!(changes)
        AiAuditEvent.create!(actor_user: current_user, event: "settings_updated", operation: "gateway_settings",
          details: { changes: changed })
      end
    end
    show
  end

  private

  def load_settings
    return render_not_found unless AiGatewaySetting.available?

    @settings = AiGatewaySetting.find(1)
  end

  def settings_json
    @settings.attributes.slice(*permitted_limits.keys)
  end

  def permitted_limits
    {
      "request_limit" => AiGatewaySetting::MAXIMUM,
      "monthly_limit_micro_usd" => 9_007_199_254_740_991,
      "daily_audio_ms_limit" => AiGatewaySetting::MAXIMUM,
      "daily_gemini_call_limit" => AiGatewaySetting::MAXIMUM,
      "requests_per_minute" => AiGatewaySetting::MAXIMUM,
      "maximum_concurrency" => AiGatewaySetting::MAXIMUM
    }
  end
end
