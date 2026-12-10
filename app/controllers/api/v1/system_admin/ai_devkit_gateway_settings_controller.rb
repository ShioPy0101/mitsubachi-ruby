class Api::V1::SystemAdmin::AiDevkitGatewaySettingsController < Api::V1::SystemAdmin::BaseController
  before_action :load_settings

  def show
    response.headers["Cache-Control"] = "private, no-store"
    render json: { data: { request_limit: @settings.request_limit } }
  end

  def update
    limit = request.request_parameters["request_limit"]
    unless limit.is_a?(Integer) && limit.between?(0, AiDevkitGatewaySetting::MAXIMUM)
      return render json: { error: { code: "invalid_settings", message: "リクエスト回数上限を確認してください" } },
        status: :unprocessable_content
    end

    @settings.with_lock do
      before = @settings.request_limit
      if before != limit
        @settings.update!(request_limit: limit)
        AiAuditEvent.create!(actor_user: current_user, event: "settings_updated", operation: "devkit_gateway_settings",
          details: { changes: { request_limit: [ before, limit ] } })
      end
    end
    show
  end

  private

  def load_settings
    return render_not_found unless AiDevkitGatewaySetting.available?

    @settings = AiDevkitGatewaySetting.find(1)
  end
end
