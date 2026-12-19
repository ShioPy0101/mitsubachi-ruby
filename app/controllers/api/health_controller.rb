class Api::HealthController < ApplicationController
  skip_forgery_protection

  def live
    render json: { status: "ok" }
  end

  # メール鍵が検証データと一致しない状態では新しいリリースへ切り替えない。
  # 鍵の状態は公開応答に含めず、サーバーログにだけ記録する。
  def ready
    ActiveRecord::Base.connection.execute("SELECT 1")
    key_status = EmailIdentityKey.status
    unless key_status.values.all?("ok")
      Rails.logger.error("[health.ready] email key verification failed hmac=#{key_status[:hmac]} encryption=#{key_status[:encryption]}")
      return render json: { status: "unavailable" }, status: :service_unavailable
    end

    render json: { status: "ready" }
  rescue ActiveRecord::ActiveRecordError
    render json: { status: "unavailable" }, status: :service_unavailable
  end
end
