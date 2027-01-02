require "test_helper"

module PushNotifications
  class ClientTest < ActiveSupport::TestCase
    class FakeClient < Client
      attr_reader :request

      def initialize(response, **options)
        super(**options)
        @response = response
      end

      private

      def perform(_uri, request)
        @request = request
        raise @response if @response.is_a?(Exception)

        @response
      end
    end

    Response = Struct.new(:code, :headers) do
      def [](name) = headers&.fetch(name, nil)
    end

    setup do
      @keys = Vapid.generate
      @subscription = PushSubscription.new(user: users(:one), **push_subscription_attributes)
    end

    test "中身を暗号化し、送り主の署名を付けて送る" do
      client = build(Response.new("201"))
      assert_equal "delivered", client.deliver(@subscription, { tag: "ai-1", path: "/organizations/1/drive" }).status

      request = client.request
      assert_equal [ "aes128gcm", "86400", "ai-1" ], [ request["Content-Encoding"], request["TTL"], request["Topic"] ]
      assert_not_includes request.body, "organizations"
      token = request["Authorization"][/\Avapid t=([^,]+), k=#{Regexp.escape(@keys[:public_key])}\z/, 1]
      claims = JSON.parse(Vapid.decode(token.split(".")[1]))
      assert_equal [ "https://fcm.googleapis.com", "mailto:admin@example.com" ], claims.values_at("aud", "sub")
    end

    test "応答を、次にすることで分ける" do
      { "410" => "gone", "404" => "gone", "429" => "retry", "503" => "retry", "400" => "rejected", "302" => "rejected" }.each do |code, status|
        assert_equal status, build(Response.new(code)).deliver(@subscription, { tag: "a" }).status, code
      end
      assert_equal 120, build(Response.new("429", { "Retry-After" => "120" })).deliver(@subscription, { tag: "a" }).retry_after
      assert_equal "retry", build(Errno::ECONNRESET.new).deliver(@subscription, { tag: "a" }).status
    end

    private

    def build(response)
      FakeClient.new(response, vapid: Vapid.new(**@keys, subject: "mailto:admin@example.com"))
    end
  end
end
