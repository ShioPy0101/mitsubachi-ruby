class CreateDiscordAccounts < ActiveRecord::Migration[8.1]
  # Discord のアカウントと利用者の対応。メールアドレスは Discord から取得しないので、Discord で登録した利用者の users.email は
  # NULL になる。
  #
  # OAuth のトークンは、認証の間に一度使うだけなので保存しない。
  def change
    create_table :discord_accounts do |t|
      t.references :user, null: false, foreign_key: true, index: { unique: true }
      # Discord が発行する、変わらない ID（snowflake）。username は本人が変更でき、別の人が取得し直せるので、識別には使わない。
      t.string :discord_user_id, null: false, index: { unique: true }
      t.string :username, null: false
      t.string :display_name, null: false
      t.timestamps
    end
  end
end
