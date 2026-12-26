class DropXTwitterTables < ActiveRecord::Migration[8.1]
  # X での認証を廃止した。X で登録した利用者はいない前提で、Discord へは移さない（別のサービスの ID なので対応付けられない）。
  #
  # 戻すと空のテーブルを作り直す。消した行は戻らない。
  def change
    drop_table :x_twitter_authentication_requests do |t|
      t.string :token_digest, null: false, index: { unique: true }
      t.string :state_digest, null: false
      t.text :code_verifier_ciphertext
      t.references :organization_signup_link, foreign_key: { on_delete: :cascade },
        index: { name: "index_x_twitter_authentication_requests_on_signup_link_id" }
      t.datetime :expires_at, null: false, index: true
      t.datetime :used_at
      t.datetime :created_at, null: false
      t.check_constraint "(used_at IS NULL) = (code_verifier_ciphertext IS NOT NULL)", name: "x_twitter_authentication_requests_verifier_until_used"
    end

    drop_table :x_twitter_accounts do |t|
      t.references :user, null: false, foreign_key: true, index: { unique: true }
      t.string :x_twitter_user_id, null: false, index: { unique: true }
      t.string :username, null: false
      t.string :display_name, null: false
      t.timestamps
    end
  end
end
