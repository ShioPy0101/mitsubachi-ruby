class CreateOrganizationSignupLinks < ActiveRecord::Migration[8.1]
  # 公開して配布し、新規の利用者がそれぞれ自分のテナントを作るための招待リンク。
  # organization_invites は確認待ちの利用者を1人しか持てず、organization_reservations はテナントを1つしか作れない。
  # どちらの制約も緩めず、リンクから作ったテナントを1件ずつ organization_reservations に記録する。
  def change
    create_table :organization_signup_links do |t|
      t.string :code, null: false, index: { unique: true }
      t.string :admin_name, null: false
      t.references :ai_usage_policy, null: false, foreign_key: { on_delete: :restrict }
      t.boolean :audio_only_uploads, null: false, default: false
      # NULL は無制限。0 は枠が尽きた状態で、無効化（revoked_at）とは別に扱う。
      t.integer :remaining_uses
      # 作成したテナントの累計。残り回数を変更しても戻さない。
      t.integer :used_count, null: false, default: 0
      t.datetime :expires_at
      t.datetime :revoked_at
      t.references :created_by_user, null: false, foreign_key: { to_table: :users }
      t.integer :lock_version, null: false, default: 0
      t.timestamps
      t.check_constraint "remaining_uses IS NULL OR remaining_uses >= 0", name: "organization_signup_links_remaining_uses_non_negative"
      t.check_constraint "used_count >= 0", name: "organization_signup_links_used_count_non_negative"
    end

    add_reference :organization_reservations, :organization_signup_link, foreign_key: true
    # リンクは新規の利用者専用なので、別のリンクを使っても1人が作れるテナントは1つだけ。
    add_reference :organization_reservations, :registrant_user, foreign_key: { to_table: :users }, index: { unique: true }
    add_check_constraint :organization_reservations, "(organization_signup_link_id IS NULL) = (registrant_user_id IS NULL)",
      name: "organization_reservations_signup_registrant"

    add_reference :email_authentications, :organization_signup_link, foreign_key: true
    # メールアドレスを確かめるまで利用者を作らないので、入力された表示名を確認まで預かる。
    add_column :email_authentications, :display_name, :string
    add_check_constraint :email_authentications, "num_nonnulls(organization_invite_id, organization_signup_link_id) <= 1",
      name: "email_authentications_single_registration_source"
  end
end
