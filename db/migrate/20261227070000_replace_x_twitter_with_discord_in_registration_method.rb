class ReplaceXTwitterWithDiscordInRegistrationMethod < ActiveRecord::Migration[8.1]
  NAME = "organization_signup_links_registration_method"

  # X での登録を廃止し、Discord に置き換える。「X のみ」のリンクは「Discord のみ」にする。
  # メールアドレスでも登録できる any に変えると、発行した管理者が認めていない方法まで開いてしまう。
  def up
    replace("x_twitter", "discord")
  end

  def down
    replace("discord", "x_twitter")
  end

  private

  def replace(from, to)
    remove_check_constraint :organization_signup_links, name: NAME
    execute "UPDATE organization_signup_links SET registration_method = '#{to}' WHERE registration_method = '#{from}'"
    add_check_constraint :organization_signup_links, "registration_method IN ('any', 'email', '#{to}')", name: NAME
  end
end
