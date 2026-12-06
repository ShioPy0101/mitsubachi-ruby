class CreateAiAuditEvents < ActiveRecord::Migration[8.1]
  def change
    create_table :ai_audit_events do |t|
      t.references :organization, foreign_key: true, index: false
      t.references :actor_user, foreign_key: { to_table: :users, on_delete: :nullify }, index: false
      t.bigint :audio_job_id
      t.bigint :analysis_id
      t.string :event, null: false
      t.string :operation, null: false
      t.jsonb :details, default: {}, null: false
      t.datetime :created_at, null: false
      t.index %i[organization_id created_at id], name: "idx_ai_audit_org_time"
      t.index %i[created_at id]
      t.index :analysis_id
    end
  end
end
