# Discord と通信せずに、認可画面へ移動して戻る流れを確かめる。
# URL の組み立てと応答の解釈は Discord::ClientTest で確かめる。
module DiscordAuthenticationHelper
  AUTH_PATH = "/api/v1/auth/discord"
  LINK_PATH = "/api/v1/me/discord_account"
  SETTINGS = { "DISCORD_CLIENT_ID" => "client", "DISCORD_CLIENT_SECRET" => "secret", "FRONTEND_URL" => "https://front.example" }.freeze

  def self.included(base)
    base.setup do
      Rails.cache.clear
      @environment = ENV.to_h.slice(*SETTINGS.keys)
      ENV.update(SETTINGS)
      @profile = Discord::Client::Profile.new(id: "42", username: "maru", display_name: "丸山")
      stub_discord { @profile }
    end
    base.teardown do
      Discord::Client.define_method(:fetch_profile, @original)
      SETTINGS.each_key { |key| ENV[key] = @environment[key] }
    end
  end

  private

  def stub_discord(&profile)
    @original ||= Discord::Client.instance_method(:fetch_profile)
    Discord::Client.define_method(:fetch_profile) { |**| profile.call }
  end

  # @return [String] 認可画面に渡した state
  def start!(path: AUTH_PATH, invite_code: nil, token: nil, referral_route: nil)
    post path, params: { invite_code: invite_code, token: token, referral_route: referral_route }.compact, as: :json
    assert_response :ok
    query = URI.decode_www_form(URI(response.parsed_body.fetch("authorization_url")).query).to_h
    assert_equal "https://front.example/auth/discord/callback", query["redirect_uri"]
    query.fetch("state")
  end

  def callback!(state, code: "code")
    post "#{AUTH_PATH}/callback", params: { state: state, code: code }, as: :json
  end

  def authenticate!(**options)
    callback!(start!(**options))
  end

  def assert_failure(status, code)
    assert_response status
    assert_equal code, response.parsed_body.dig("error", "code")
  end
end
