class EmailAuthenticationMailer < ApplicationMailer
  def registration_link
    # organization は、更新前にキューに入ったメールのために残す。公開の招待リンクでは名前を載せない（nil）。
    @organization_name = params[:organization_name] || params[:organization]&.name
    @creates_organization = params[:creates_organization]
    assign_authentication_mail_values

    mail(
      to: params[:email],
      subject: "【Mitsubachi】アカウント登録のご案内"
    )
  end

  def login_link
    @organizations = params.fetch(:organizations)
    assign_authentication_mail_values
    @login_code = @authentication.login_code&.scan(/.{4}/)&.join(" ")

    mail(
      to: params[:email],
      subject: "【Mitsubachi】ログインリンクのご案内"
    )
  end

  def discord_link
    @link_url = frontend_url("/settings/discord-link", token: authentication_token)

    mail(
      to: params.fetch(:authentication).email,
      subject: "Discordアカウントの連携について"
    )
  end

  private

  def assign_authentication_mail_values
    @authentication = params.fetch(:authentication)
    @auth_url = authentication_url(authentication_token, @authentication.purpose)
    @issued_at = format_mail_time(@authentication.created_at)
    @expires_at = format_mail_time(@authentication.expires_at)
  end

  def authentication_token
    params[:token].presence || params.fetch(:authentication).delivery_token.presence ||
      raise(ArgumentError, "Email authentication delivery token is unavailable")
  end

  def authentication_url(token, purpose)
    frontend_url("/auth/verify", token: token, purpose: purpose)
  end

  def frontend_url(path, **query)
    "#{ENV.fetch("FRONTEND_URL")}#{path}?#{Rack::Utils.build_query(query)}"
  end

  def format_mail_time(time)
    I18n.l(time.in_time_zone, format: :mitsubachi_mail, locale: :ja)
  end
end
