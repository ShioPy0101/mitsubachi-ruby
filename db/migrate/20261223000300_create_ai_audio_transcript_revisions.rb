class CreateAiAudioTranscriptRevisions < ActiveRecord::Migration[8.1]
  # 人が文章区間の本文を直した履歴。AI の出力（語・補正・文章区間）は書き換えない。
  # 文章区間は全体補正などのたびに作り直されて ID が変わるため、編集は語の範囲（最初と最後の語）に結びつける。
  # edits は編集した範囲ごとに 1 行で、最初に編集したときの AI の本文と元の時刻を持つ（リビジョン 0 に当たる）。
  # revisions は追記だけの履歴（Git のコミットに近い）。親を持ち、復元も新しいリビジョンとして積む。
  def change
    create_table :ai_audio_transcript_edits do |t|
      t.references :ai_audio_job, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.bigint :first_word_id, null: false
      t.bigint :last_word_id, null: false
      t.text :original_text, null: false
      t.bigint :original_start_ms, null: false
      t.bigint :original_end_ms, null: false
      t.integer :original_word_count, null: false
      t.integer :head_number, null: false, default: 0
      t.timestamps
    end
    add_index :ai_audio_transcript_edits, %i[ai_audio_job_id first_word_id last_word_id], unique: true,
      name: "idx_audio_transcript_edit_words"
    add_check_constraint :ai_audio_transcript_edits,
      "original_start_ms >= 0 AND original_end_ms >= original_start_ms AND original_word_count > 0 AND head_number >= 0",
      name: "ai_audio_transcript_edit_bounds"

    create_table :ai_audio_transcript_revisions do |t|
      t.references :ai_audio_transcript_edit, null: false, foreign_key: { on_delete: :cascade }, index: false
      # 1 から。0 は AI の本文（edits.original_text）。parent_number は直前のリビジョン。
      t.integer :number, null: false
      t.integer :parent_number, null: false
      t.text :text, null: false
      t.references :user, foreign_key: { on_delete: :nullify }, index: true
      # 過去のリビジョンへ戻したときの戻し先（0 は AI の本文）。
      t.integer :restored_from_number
      t.datetime :created_at, null: false
    end
    add_index :ai_audio_transcript_revisions, %i[ai_audio_transcript_edit_id number], unique: true,
      name: "idx_audio_transcript_revision_number"
    add_check_constraint :ai_audio_transcript_revisions,
      "number > 0 AND parent_number = number - 1 AND (restored_from_number IS NULL OR restored_from_number BETWEEN 0 AND number - 1)",
      name: "ai_audio_transcript_revision_order"
  end
end
