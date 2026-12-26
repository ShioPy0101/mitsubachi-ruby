require "net/http"

module XTwitter
  # X の OAuth 2.0（Authorization Code Flow with PKCE）で、認可した本人の ID・ユーザー名・表示名を取得する。
  #
  # Client Secret を持たない public client として呼び出す。本番サーバーに秘密情報を置かずに済む。認可コードの横取りは、
  # 認証ごとに作る PKCE の verifier と、X に登録したコールバック URL の完全一致で防ぐ。
  #
  # アクセストークンは本人の情報を1回読むためだけに使い、このクラスの外へ返さない。保存もログ出力もしない。
  # https://docs.x.com/fundamentals/authentication/oauth-2-0/authorization-code
  class Client
    AUTHORIZE_URL = "https://x.com/i/oauth2/authorize"
    TOKEN_URL = "https://api.x.com/2/oauth2/token"
    ME_URL = "https://api.x.com/2/users/me"
    # GET /2/users/me は users.read だけでは呼べず、tweet.read も求める。投稿は読まない。
    # 継続して使わないので、更新用のトークンが発行される offline.access は求めない。
    SCOPES = %w[users.read tweet.read].freeze
    OPEN_TIMEOUT = 5
    READ_TIMEOUT = 10
    NETWORK_ERRORS = [ Timeout::Error, SystemCallError, SocketError, IOError, OpenSSL::SSL::SSLError, Net::ProtocolError ].freeze

    # 認可コードを X が受け付けない。期限切れ（30秒）や使用済みなど、利用者がやり直せば解決する。
    class Rejected < StandardError; end
    # X の障害・利用枠の超過・設定の誤り。利用者のやり直しでは解決しない。
    class Unavailable < StandardError; end

    Profile = Data.define(:id, :username, :display_name)

    def self.configured?
      ENV["X_TWITTER_CLIENT_ID"].present?
    end

    def initialize(client_id: ENV.fetch("X_TWITTER_CLIENT_ID"))
      @client_id = client_id
    end

    def authorization_url(state:, code_verifier:, redirect_uri:)
      challenge = Digest::SHA256.base64digest(code_verifier).tr("+/", "-_").delete("=")
      query = { response_type: "code", client_id: @client_id, redirect_uri: redirect_uri, scope: SCOPES.join(" "), state: state,
        code_challenge: challenge, code_challenge_method: "S256" }
      # X の例に合わせ、空白は + ではなく %20 にする。
      "#{AUTHORIZE_URL}?#{URI.encode_www_form(query).gsub("+", "%20")}"
    end

    # @return [Profile]
    # @raise [Rejected, Unavailable]
    def fetch_profile(code:, code_verifier:, redirect_uri:)
      read_profile(exchange(code, code_verifier, redirect_uri))
    end

    private

    def exchange(code, code_verifier, redirect_uri)
      request = Net::HTTP::Post.new(URI(TOKEN_URL))
      # public client は Authorization ヘッダーの代わりに、本文の client_id で名乗る。
      request.set_form_data(grant_type: "authorization_code", client_id: @client_id, code: code, code_verifier: code_verifier, redirect_uri: redirect_uri)
      response = perform(request)
      # 400 だけが認可コードの問題。401 はクライアントの設定（X のアプリの種類が confidential client のままなど）、403・429 は利用枠など運営側の問題。
      raise Rejected, "token status=400" if response.code.to_i == 400

      parse(response, "token")["access_token"].presence || raise(Unavailable, "token response has no access_token")
    end

    def read_profile(access_token)
      request = Net::HTTP::Get.new(URI(ME_URL))
      request["Authorization"] = "Bearer #{access_token}"
      data = parse(perform(request), "users/me")["data"]
      id, username, name = data.values_at("id", "username", "name") if data.is_a?(Hash)
      raise Unavailable, "users/me response is invalid" unless id.to_s.match?(/\A\d+\z/) && username.present?

      Profile.new(id: id.to_s, username: username.to_s, display_name: display_name(name) || username.to_s)
    end

    # 表示名は X で自由に付けられる。利用者の表示名で使えない制御文字を除き、残らなければ使わない。
    def display_name(name)
      name.to_s.gsub(/[[:cntrl:]]/, " ").strip.first(100).presence
    end

    # 応答の本文にはトークンや認可コードに関わる値が入り得るので、例外には状態だけを含める。
    def parse(response, stage)
      raise Unavailable, "#{stage} status=#{response.code}" unless response.code.to_i == 200

      body = JSON.parse(response.body)
      body.is_a?(Hash) ? body : raise(Unavailable, "#{stage} response is invalid")
    rescue JSON::ParserError
      raise Unavailable, "#{stage} response is not JSON"
    end

    def perform(request)
      uri = request.uri
      Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT) { |http| http.request(request) }
    rescue *NETWORK_ERRORS => error
      raise Unavailable, "#{uri.path} #{error.class}"
    end
  end
end
