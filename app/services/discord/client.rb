require "net/http"

module Discord
  # Discord の OAuth 2.0（Authorization Code Flow、Confidential Client + PKCE）で、認可した本人の ID・ユーザー名・表示名を取得する。
  #
  # アクセストークンは本人の情報を1回読むためだけに使い、このクラスの外へ返さない。Discord は求めなくてもリフレッシュトークンを
  # 発行するが、読み取らずに捨てる。どちらも保存もログ出力もしない。
  # https://docs.discord.com/developers/topics/oauth2
  class Client
    AUTHORIZE_URL = "https://discord.com/oauth2/authorize"
    TOKEN_URL = "https://discord.com/api/oauth2/token"
    ME_URL = "https://discord.com/api/v10/users/@me"
    # 本人の ID と名前だけを読む。メールアドレス（email）・サーバー一覧（guilds）・Bot などの権限は求めない。
    SCOPE = "identify"
    # Discord は、この形式の User-Agent が無い要求を遮断することがある。
    # https://docs.discord.com/developers/reference#user-agent
    USER_AGENT = "DiscordBot (https://github.com/ShioPy0101/mitsubachi-ruby, 1.0)"
    OPEN_TIMEOUT = 5
    READ_TIMEOUT = 10
    NETWORK_ERRORS = [ Timeout::Error, SystemCallError, SocketError, IOError, OpenSSL::SSL::SSLError, Net::ProtocolError ].freeze

    # 認可コードを Discord が受け付けない。期限切れや使用済みなど、利用者がやり直せば解決する。
    class Rejected < StandardError; end
    # Discord の障害・利用枠の超過・設定の誤り。利用者のやり直しでは解決しない。
    class Unavailable < StandardError; end

    Profile = Data.define(:id, :username, :display_name)

    def self.configured?
      ENV["DISCORD_CLIENT_ID"].present? && ENV["DISCORD_CLIENT_SECRET"].present?
    end

    def initialize(client_id: ENV.fetch("DISCORD_CLIENT_ID"), client_secret: ENV.fetch("DISCORD_CLIENT_SECRET"))
      @client_id = client_id
      @client_secret = client_secret
    end

    def authorization_url(state:, code_verifier:, redirect_uri:)
      challenge = Digest::SHA256.base64digest(code_verifier).tr("+/", "-_").delete("=")
      query = { response_type: "code", client_id: @client_id, redirect_uri: redirect_uri, scope: SCOPE, state: state,
        code_challenge: challenge, code_challenge_method: "S256" }
      "#{AUTHORIZE_URL}?#{URI.encode_www_form(query)}"
    end

    # @return [Profile]
    # @raise [Rejected, Unavailable]
    def fetch_profile(code:, code_verifier:, redirect_uri:)
      read_profile(exchange(code, code_verifier, redirect_uri))
    end

    private

    def exchange(code, code_verifier, redirect_uri)
      request = Net::HTTP::Post.new(URI(TOKEN_URL))
      request.basic_auth(@client_id, @client_secret)
      request.set_form_data(grant_type: "authorization_code", code: code, code_verifier: code_verifier, redirect_uri: redirect_uri)
      response = perform(request)
      # 400 だけが認可コードの問題。401 はクライアントの設定、403・429 は遮断や利用枠など運営側の問題。
      raise Rejected, "token status=400" if response.code.to_i == 400

      parse(response, "token")["access_token"].presence || raise(Unavailable, "token response has no access_token")
    end

    # 応答にはアバターなども含まれるが、登録とログインに使う3つだけを取り出す。
    def read_profile(access_token)
      request = Net::HTTP::Get.new(URI(ME_URL))
      request["Authorization"] = "Bearer #{access_token}"
      id, username, global_name = parse(perform(request), "users/@me").values_at("id", "username", "global_name")
      raise Unavailable, "users/@me response is invalid" unless id.to_s.match?(/\A\d+\z/) && username.present?

      Profile.new(id: id.to_s, username: username.to_s, display_name: display_name(global_name) || username.to_s)
    end

    # 表示名（global_name）は Discord で自由に付けられ、未設定なら null になる。利用者の表示名で使えない制御文字を除き、
    # 残らなければ使わない。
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
      request["User-Agent"] = USER_AGENT
      uri = request.uri
      Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: OPEN_TIMEOUT, read_timeout: READ_TIMEOUT) { |http| http.request(request) }
    rescue *NETWORK_ERRORS => error
      raise Unavailable, "#{uri.path} #{error.class}"
    end
  end
end
