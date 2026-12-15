# Provider quotas as the Gateway last reported them: limits, usage, and why
# requests wait. Read-only; limits are part of each environment's Gateway
# deployment settings.
class Api::V1::SystemAdmin::AiProviderQuotaController < Api::V1::SystemAdmin::BaseController
  def show
    response.headers["Cache-Control"] = "private, no-store"
    status = AiProviderQuotaStatus.current
    render json: { data: status&.summary || { observed_at: nil, refreshed_at: nil, stale: true, pools: [], workers_ai_neurons: nil } }
  end
end
