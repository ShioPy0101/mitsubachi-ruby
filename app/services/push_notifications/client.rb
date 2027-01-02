require "net/http"

module PushNotifications
  # ブラウザの配信元へ、暗号化した通知を1通渡す（RFC 8030）。
  class Client
    OPEN_TIMEOUT = 5
    READ_TIMEOUT = 10
    TTL = PushDelivery::EXPIRES_IN.to_i
    NETWORK_ERRORS = Discord::Client::NETWORK_ERRORS

    # status: delivered（受け付けた）、gone（端末の登録が無くなった）、retry（後で送り直す）、rejected（送り直しても通らない）
    Result = Data.define(:status, :code, :retry_after)

    def initialize(vapid: Vapid.from_env)
      @vapid = vapid
    end

    # @param payload [Hash]
    # @return [Result]
    def deliver(subscription, payload)
      uri = subscription.uri
      request = Net::HTTP::Post.new(uri, {
        "Authorization" => @vapid.authorization("https://#{uri.host}"),
        "Content-Encoding" => "aes128gcm", "Content-Type" => "application/octet-stream",
        "TTL" => TTL.to_s, "Urgency" => "normal", "Topic" => payload.fetch(:tag)
      })
      request.body = MessageEncryption.encrypt(JSON.generate(payload),
        p256dh: Vapid.decode(subscription.p256dh), auth: Vapid.decode(subscription.auth))
      result_of(perform(uri, request))
    rescue *NETWORK_ERRORS => error
      Result.new("retry", error.class.name, nil)
    end

    private

    # 転送には従わない。転送先は、許した配信元とは限らない。
    def perform(uri, request)
      Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT) { |http| http.request(request) }
    end

    def result_of(response)
      code = response.code.to_i
      status = case code
      when 200..299 then "delivered"
      when 404, 410 then "gone"
      when 429, 500..599 then "retry"
      else "rejected"
      end
      Result.new(status, code.to_s, Integer(response["Retry-After"].to_s, 10, exception: false))
    end
  end
end
