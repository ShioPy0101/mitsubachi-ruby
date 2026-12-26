class CreateXTwitterAccounts < ActiveRecord::Migration[8.1]
  # X（Twitter）のアカウントと利用者の対応。X はメールアドレスを返さないので、X で登録した利用者の users.email は NULL になる。
  # 架空のアドレスで埋めると、通知の誤送信や、後から本人が登録するアドレスとの衝突を招く。
  # メールアドレスの一意制約（LOWER(email)）は NULL どうしを重複とみなさないので、そのまま使える。
  #
  # OAuth のアクセストークンは、認証の間に一度使うだけなので保存しない。
  def change
    # X で登録した利用者がいると、戻すときに NOT NULL 違反で止まる。消してよいかは人が判断する。
    change_column_null :users, :email, true

    create_table :x_twitter_accounts do |t|
      t.references :user, null: false, foreign_key: true, index: { unique: true }
      # X が発行する、変わらない ID。username は本人が変更でき、別の人が取得し直せるので、識別には使わない。
      t.string :x_twitter_user_id, null: false, index: { unique: true }
      t.string :username, null: false
      t.string :display_name, null: false
      t.timestamps
    end
  end
end
