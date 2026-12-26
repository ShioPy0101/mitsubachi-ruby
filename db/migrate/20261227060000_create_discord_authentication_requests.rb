class CreateDiscordAuthenticationRequests < ActiveRecord::Migration[8.1]
  # Discord の認可画面へ移動してから戻るまでの途中の状態。Cookie セッションはブラウザ側に状態があり、削除する前の Cookie を
  # 送り直されると使用済みだと分からない。サーバー側で使用済みを記録し、1つの認証を一度しか確定できないようにする。
  def change
    create_table :discord_authentication_requests do |t|
      # Cookie に置く ID と、認可画面に渡す state。DB を読まれても使えないよう、どちらもハッシュだけを持つ。
      t.string :token_digest, null: false, index: { unique: true }
      t.string :state_digest, null: false
      # Discord へ送るので元の値が要る。使用した時点で消す。
      t.text :code_verifier_ciphertext
      # 新規登録に使う招待リンク。ログインと連携では NULL。
      t.references :organization_signup_link, foreign_key: { on_delete: :cascade },
        index: { name: "index_discord_authentication_requests_on_signup_link_id" }
      # アカウント連携を始めた利用者。登録とログインでは NULL。
      t.references :user, foreign_key: { on_delete: :cascade }
      t.datetime :expires_at, null: false, index: true
      t.datetime :used_at
      t.datetime :created_at, null: false
      t.check_constraint "(used_at IS NULL) = (code_verifier_ciphertext IS NOT NULL)", name: "discord_authentication_requests_verifier_until_used"
      # 登録と連携を1つの認証で兼ねない。
      t.check_constraint "organization_signup_link_id IS NULL OR user_id IS NULL", name: "discord_authentication_requests_single_purpose"
    end
  end
end
