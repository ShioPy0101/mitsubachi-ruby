require "test_helper"

class EmailAuthenticationMailerTest < ActionMailer::TestCase
  include ActiveSupport::Testing::TimeHelpers

  setup do
    @frontend_url = ENV["FRONTEND_URL"]
    ENV["FRONTEND_URL"] = "https://front.example"
  end

  teardown do
    ENV["FRONTEND_URL"] = @frontend_url
    travel_back
  end

  test "Discord の連携のメールは、登録済みのアドレスへ連携専用のリンクを送る" do
    authentication, token = Auth::DiscordLinkVerification.issue!(users(:one))
    mail = EmailAuthenticationMailer.with(authentication: authentication, token: token).discord_link

    assert_equal [ users(:one).email ], mail.to
    assert_equal "Discordアカウントの連携について", mail.subject
    url = "https://front.example/settings/discord-link?token=#{token}"
    [ mail.text_part.decoded, mail.html_part.decoded ].each do |body|
      [ "以下のリンクから、Discordアカウントの連携に進んでください。", "Discordアカウントの連携へ進む", url,
        "この操作に心当たりがない場合は、このメールを破棄してください。" ].each { |text| assert_includes body, text }
    end
  end

  test "ログインのメールは、申し込んだブラウザ向けの確認コードがあるときだけ載せる" do
    token = "login-code-token"
    authentication = EmailAuthentication.create!(email: users(:one).email, token: Digest::SHA256.hexdigest(token),
      expires_at: 15.minutes.from_now, purpose: "login", delivery_token: token)
    bodies = lambda do
      mail = EmailAuthenticationMailer.with(email: authentication.email, organizations: [], authentication: authentication).login_link
      [ mail.text_part.decoded, mail.html_part.decoded ]
    end
    bodies.call.each { |body| assert_not_includes body, "確認コード" }

    authentication.update!(code_digest: EmailAuthentication.code_digest(authentication.login_code.to_s, "binding"))
    bodies.call.each { |body| assert_includes body, authentication.login_code.scan(/.{4}/).join(" ") }
  end

  test "registration link mail clearly describes account registration" do
    travel_to Time.zone.local(2026, 7, 19, 22, 30, 0) do
      organization = organizations(:one)
      raw_token = "registration-mail-token"
      authentication = EmailAuthentication.create!(
        email: "registration-mail@example.com",
        token: Digest::SHA256.hexdigest(raw_token),
        expires_at: 15.minutes.from_now,
        purpose: "registration",
        delivery_token: raw_token,
        organization_invite: organization_invites(:one)
      )

      mail = EmailAuthenticationMailer.with(
        email: authentication.email,
        organization: organization,
        authentication: authentication
      ).registration_link

      auth_url = "https://front.example/auth/verify?token=#{raw_token}&purpose=registration"
      text_body = mail.text_part.decoded
      html_body = mail.html_part.decoded

      assert_equal [ "registration-mail@example.com" ], mail.to
      assert_equal "【Mitsubachi】アカウント登録のご案内", mail.subject
      assert mail.text_part.present?
      assert mail.html_part.present?
      assert_includes text_body, "Mitsubachiへのアカウント登録のご案内です。"
      assert_includes text_body, "「#{organization.name}」への招待が届いています。"
      assert_includes text_body, auth_url
      assert_includes text_body, "発行日時: 2026年7月19日 22:30 JST"
      assert_includes text_body, "有効期限: 2026年7月19日 22:45 JST"
      assert_includes text_body, "このリンクは一度使用すると無効になります。"
      assert_includes text_body, "このメールに心当たりがない場合は、リンクを開かずにこのメールを破棄してください。"
      assert_includes text_body, "※このメールは送信専用です。返信いただいても確認できません。"
      assert_includes html_body, "アカウント登録を完了する"
      assert_includes html_body, raw_token
      assert_equal 1, text_body.scan(raw_token).count
      assert_equal 2, html_body.scan(raw_token).count
      assert_operator authentication.created_at, :<, authentication.expires_at
      assert_match(/2026年7月19日 22:30 JST/, text_body)
      refute_includes text_body, "ログインリクエスト"
      refute_includes text_body, "Mitsubachiにログインする"
    end
  end

  test "login link mail does not imply that login targets one organization" do
    travel_to Time.zone.local(2026, 7, 19, 22, 30, 0) do
      login_organizations = [
        Organization.create!(name: "Local Organization"),
        Organization.create!(name: "Customer Organization")
      ]
      raw_token = "login-mail-token"
      authentication = EmailAuthentication.create!(
        email: "login-mail@example.com",
        token: Digest::SHA256.hexdigest(raw_token),
        expires_at: 15.minutes.from_now,
        purpose: "login",
        delivery_token: raw_token
      )

      mail = EmailAuthenticationMailer.with(
        email: authentication.email,
        organizations: login_organizations,
        authentication: authentication
      ).login_link

      auth_url = "https://front.example/auth/verify?token=#{raw_token}&purpose=login"
      text_body = mail.text_part.decoded
      html_body = mail.html_part.decoded

      assert_equal [ "login-mail@example.com" ], mail.to
      assert_equal "【Mitsubachi】ログインリンクのご案内", mail.subject
      assert mail.text_part.present?
      assert mail.html_part.present?
      assert_includes text_body, "Mitsubachiへのログインリクエストを受け付けました。"
      assert_equal 1, text_body.scan("対象組織:").count
      assert_equal 1, html_body.scan("対象組織:").count
      login_organizations.each do |organization|
        assert_includes text_body, "- #{organization.name}"
        assert_includes html_body, "<li>#{organization.name}</li>"
      end
      assert_includes text_body, auth_url
      assert_includes text_body, "発行日時: 2026年7月19日 22:30 JST"
      assert_includes text_body, "有効期限: 2026年7月19日 22:45 JST"
      assert_includes text_body, "このリンクは一度使用すると無効になります。"
      assert_includes text_body, "ログイン操作に心当たりがない場合は、リンクを開かずにこのメールを破棄してください。"
      assert_includes text_body, "パスワード変更などの操作は不要です。"
      assert_includes text_body, "※このメールは送信専用です。返信いただいても確認できません。"
      assert_includes html_body, "Mitsubachiにログインする"
      assert_includes html_body, raw_token
      assert_equal 1, text_body.scan(raw_token).count
      assert_equal 2, html_body.scan(raw_token).count
      assert_operator authentication.created_at, :<, authentication.expires_at
      assert_match(/2026年7月19日 22:30 JST/, text_body)
      refute_includes text_body, "アカウント登録"
      refute_includes text_body, "招待が届いています"
    end
  end

  test "parameterized login link accepts existing queued token params" do
    travel_to Time.zone.local(2026, 7, 19, 22, 30, 0) do
      authentication = EmailAuthentication.create!(
        email: "queued-login@example.com",
        token: Digest::SHA256.hexdigest("queued-login-token"),
        expires_at: 15.minutes.from_now,
        purpose: "login"
      )

      message = EmailAuthenticationMailer.with(
        email: authentication.email,
        token: "queued-login-token",
        organizations: [ organizations(:one) ],
        authentication: authentication
      ).login_link.message

      assert_equal "【Mitsubachi】ログインリンクのご案内", message.subject
      assert_includes message.text_part.decoded, "queued-login-token"
    end
  end

  test "parameterized registration link accepts existing queued token params" do
    travel_to Time.zone.local(2026, 7, 19, 22, 30, 0) do
      authentication = EmailAuthentication.create!(
        email: "queued-registration@example.com",
        token: Digest::SHA256.hexdigest("queued-registration-token"),
        expires_at: 15.minutes.from_now,
        purpose: "registration",
        organization_invite: organization_invites(:one)
      )

      message = EmailAuthenticationMailer.with(
        email: authentication.email,
        token: "queued-registration-token",
        organization: organizations(:one),
        authentication: authentication
      ).registration_link.message

      assert_equal "【Mitsubachi】アカウント登録のご案内", message.subject
      assert_includes message.text_part.decoded, "queued-registration-token"
    end
  end
end
