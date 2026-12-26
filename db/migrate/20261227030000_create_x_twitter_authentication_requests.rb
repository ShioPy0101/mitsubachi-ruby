class CreateXTwitterAuthenticationRequests < ActiveRecord::Migration[8.1]
  # X（Twitter）の認可画面へ移動してから戻るまでの途中の状態。Cookie セッションはブラウザ側に状態があり、削除する前の Cookie を
  # 送り直されると使用済みだと分からない。サーバー側で使用済みを記録し、1つの認証を一度しか確定できないようにする。
  def change
    create_table :x_twitter_authentication_requests do |t|
      # Cookie に置く ID と、認可画面に渡す state。DB を読まれても使えないよう、どちらもハッシュだけを持つ。
      t.string :token_digest, null: false, index: { unique: true }
      t.string :state_digest, null: false
      # X へ送るので元の値が要る。使用した時点で消す。
      t.text :code_verifier_ciphertext
      t.references :organization_signup_link, foreign_key: { on_delete: :cascade },
        index: { name: "index_x_twitter_authentication_requests_on_signup_link_id" }
      t.datetime :expires_at, null: false, index: true
      t.datetime :used_at
      t.datetime :created_at, null: false
      t.check_constraint "(used_at IS NULL) = (code_verifier_ciphertext IS NOT NULL)", name: "x_twitter_authentication_requests_verifier_until_used"
    end
  end
end
