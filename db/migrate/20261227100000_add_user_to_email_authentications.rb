class AddUserToEmailAuthentications < ActiveRecord::Migration[8.1]
  # Discord アカウント連携の本人確認（purpose = discord_link）は、申請した利用者だけが使える。メールアドレスは後から
  # 別の利用者のものになり得るので、アドレスではなく利用者に結び付ける。
  def change
    add_reference :email_authentications, :user, foreign_key: { on_delete: :cascade }
    # ログイン・登録用のリンクが連携に、連携用のリンクがログイン・登録に使える行を作らせない。
    add_check_constraint :email_authentications, "(purpose = 'discord_link') = (user_id IS NOT NULL)",
      name: "email_authentications_discord_link_user"
  end
end
