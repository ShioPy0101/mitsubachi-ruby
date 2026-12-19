class CreateAiAudioExportRequests < ActiveRecord::Migration[8.1]
  def change
    create_table :ai_audio_export_requests do |t|
      t.references :ai_audio_job, null: false, foreign_key: { on_delete: :cascade }
      t.references :user, null: false, foreign_key: { on_delete: :cascade }
      t.string :token_digest, null: false
      t.jsonb :ranges, null: false
      t.integer :selected_count, null: false
      t.datetime :expires_at, null: false
      t.datetime :authorized_at
      t.timestamps
    end
    add_index :ai_audio_export_requests, :token_digest, unique: true
    add_index :ai_audio_export_requests, :expires_at
  end
end
