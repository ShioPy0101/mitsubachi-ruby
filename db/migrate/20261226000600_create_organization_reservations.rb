class CreateOrganizationReservations < ActiveRecord::Migration[8.1]
  # テナント作成の予約。招待コードの利用者がメール認証を終えたときに、初めて organizations の行を作る。
  # 期限切れや認証の失敗で使われない組織が残らず、正式なテナントの一覧にも混ざらない。
  #
  # 招待コードは organization_invites をそのまま使い、参照先が組織か予約かのどちらか1つであることを制約で守る。
  # 種別の列を別に持つと参照先と食い違えるため、参照先を種別とする。
  def change
    create_table :organization_reservations do |t|
      t.string :admin_name, null: false
      # 指定が無ければ、作るときに招待コードの利用者の表示名から決める。
      t.string :organization_name
      t.boolean :audio_only_uploads, null: false, default: false
      t.references :ai_usage_policy, null: false, foreign_key: { on_delete: :restrict }
      t.references :created_by_user, null: false, foreign_key: { to_table: :users }
      # 1つの予約から組織を2つ作らない。
      t.references :organization, foreign_key: true, index: { unique: true }
      t.datetime :completed_at
      t.datetime :cancelled_at
      t.timestamps
      t.check_constraint "(organization_id IS NULL) = (completed_at IS NULL)", name: "organization_reservations_completion"
      t.check_constraint "completed_at IS NULL OR cancelled_at IS NULL", name: "organization_reservations_single_outcome"
    end

    change_column_null :organization_invites, :organization_id, true
    add_reference :organization_invites, :organization_reservation, foreign_key: true, index: false
    # 予約に有効な招待コードは1つだけ。再発行は前のコードを取り消してから行う。
    add_index :organization_invites, :organization_reservation_id, name: "index_organization_invites_on_reservation"
    add_index :organization_invites, :organization_reservation_id, unique: true, where: "used_at IS NULL AND revoked_at IS NULL",
      name: "index_active_organization_invites_on_reservation"
    add_check_constraint :organization_invites, "num_nonnulls(organization_id, organization_reservation_id) = 1",
      name: "organization_invites_single_destination"
  end
end
