require "test_helper"

module Discord
  class ClientTest < ActiveSupport::TestCase
    Response = Data.define(:code, :body)

    # 外部と通信せず、送ろうとした要求を記録する。
    class FakeClient < Client
      attr_reader :requests

      def initialize(*responses)
        super(client_id: "client", client_secret: "secret")
        @responses = responses
        @requests = []
      end

      private

      def perform(request)
        @requests << request
        @responses.shift
      end
    end

    test "認可画面の URL に PKCE を付け、identify だけを求める" do
      url = URI(FakeClient.new.authorization_url(state: "st", code_verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", redirect_uri: "https://front.example/auth/discord/callback"))
      assert_equal "https://discord.com/oauth2/authorize", "#{url.scheme}://#{url.host}#{url.path}"
      # RFC 7636 の付録 B の例。
      assert_equal({ "response_type" => "code", "client_id" => "client", "redirect_uri" => "https://front.example/auth/discord/callback",
        "scope" => "identify", "state" => "st", "code_challenge" => "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", "code_challenge_method" => "S256" },
        URI.decode_www_form(url.query).to_h)
    end

    test "認可コードを交換し、ID・ユーザー名・表示名だけを返す" do
      client = FakeClient.new(ok(access_token: "AT", refresh_token: "RT"), ok(id: "80351110224678912", username: "maru", global_name: "丸\u0000山 ", avatar: "x"))
      profile = fetch(client)
      assert_equal({ id: "80351110224678912", username: "maru", display_name: "丸 山" }, profile.to_h)
      token, me = client.requests
      assert_equal "https://discord.com/api/oauth2/token", token.uri.to_s
      assert_equal "Basic #{[ "client:secret" ].pack("m0")}", token["Authorization"]
      assert_equal({ "grant_type" => "authorization_code", "code" => "code", "code_verifier" => "verifier", "redirect_uri" => "https://front.example/cb" },
        URI.decode_www_form(token.body).to_h)
      assert_equal [ "https://discord.com/api/v10/users/@me", "Bearer AT" ], [ me.uri.to_s, me["Authorization"] ]
    end

    test "表示名が未設定か、使える文字が残らなければユーザー名を使う" do
      [ nil, " \n" ].each do |name|
        assert_equal "maru", fetch(FakeClient.new(ok(access_token: "AT"), ok(id: "42", username: "maru", global_name: name))).display_name
      end
    end

    test "Discord が求める形式の User-Agent を送る" do
      sent = nil
      http = Object.new
      http.define_singleton_method(:request) { |request| sent = request["User-Agent"]; Response.new("400", "") }
      original = Net::HTTP.method(:start)
      Net::HTTP.define_singleton_method(:start) { |*, **, &block| block.call(http) }
      assert_raises(Client::Rejected) { fetch(Client.new(client_id: "client", client_secret: "secret")) }
      assert_match(/\ADiscordBot \(https:.+, [\d.]+\)\z/, sent)
    ensure
      Net::HTTP.define_singleton_method(:start, original) if original
    end

    test "認可コードの問題と Discord 側の問題を区別し、例外に応答の本文を含めない" do
      assert_raises(Client::Rejected) { fetch(FakeClient.new(Response.new("400", "leaked"))) }
      [ [ Response.new("401", "leaked") ], [ Response.new("503", "leaked") ], [ Response.new("200", "leaked") ], [ ok({}) ],
        [ ok(access_token: "AT"), Response.new("403", "leaked") ], [ ok(access_token: "AT"), ok(id: "leaked", username: "a") ],
        [ ok(access_token: "AT"), ok([ "leaked" ]) ] ].each do |responses|
        error = assert_raises(Client::Unavailable) { fetch(FakeClient.new(*responses)) }
        assert_not_includes error.message, "leaked"
      end
    end

    private

    def ok(body)
      Response.new("200", body.to_json)
    end

    def fetch(client)
      client.fetch_profile(code: "code", code_verifier: "verifier", redirect_uri: "https://front.example/cb")
    end
  end
end
