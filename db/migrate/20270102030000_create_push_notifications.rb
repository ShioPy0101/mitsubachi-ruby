class CreatePushNotifications < ActiveRecord::Migration[8.1]
  def change
    create_table :push_subscriptions do |t|
      t.references :user, null: false, foreign_key: true
      # 端末のブラウザごとに異なる送信先の URL。
      t.text :endpoint, null: false, index: { unique: true }
      t.string :p256dh, null: false
      t.string :auth, null: false
      t.timestamps
    end

    create_table :push_deliveries do |t|
      t.references :ai_audio_submission, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.references :push_subscription, null: false, foreign_key: { on_delete: :cascade }
      t.string :state, null: false, default: "pending"
      t.integer :attempts, null: false, default: 0
      t.datetime :next_attempt_at, null: false
      t.timestamps
      t.index %i[ai_audio_submission_id push_subscription_id], unique: true, name: "idx_push_delivery_once"
      t.index :next_attempt_at, where: "state = 'pending'", name: "idx_push_delivery_due"
      t.check_constraint "state IN ('pending', 'delivered', 'failed')", name: "push_deliveries_state"
    end

    # 終わったことを知らせ終えた時刻。再試行で動き出すと NULL に戻す。
    add_column :ai_audio_submissions, :completion_notified_at, :datetime
    # この機能より前に始めた処理は知らせない。
    reversible { |direction| direction.up { execute "UPDATE ai_audio_submissions SET completion_notified_at = CURRENT_TIMESTAMP" } }
    add_index :ai_audio_submissions, :started_at, where: "completion_notified_at IS NULL", name: "idx_ai_audio_submission_unnotified"
  end
end
