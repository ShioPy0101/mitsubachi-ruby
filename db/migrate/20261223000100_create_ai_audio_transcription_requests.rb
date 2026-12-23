class CreateAiAudioTranscriptionRequests < ActiveRecord::Migration[8.1]
  # プロバイダーへの一括文字起こし要求と、その HTTP 2xx の答えを、使う前に要求単位で1回だけ保存する。
  # 結合した要求でも答えは1行で、どの録音にも帰属を決められない文字（unplaced）もここに1回だけ持つ。
  # バッチは答えを得た要求を指す。答えを得た後に処理が失敗したバッチは、この答えを使い直し、プロバイダーへ送り直さない。
  def change
    create_table :ai_audio_transcription_requests do |t|
      t.references :organization, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.string :dispatch_id
      t.string :gateway_request_id
      t.string :model
      # 要求に載せたバッチ（要求の中の順）と、各部分が送った音声と元音声のどこにあったか。
      t.bigint :batch_ids, null: false, array: true
      t.bigint :request_ms, null: false
      t.jsonb :parts, null: false
      # answered: 読めた答え（response にプロバイダーの断片、unplaced に帰属の決まらない文字）。
      # unusable: 読めなかった答え（unusable に受け取ったまま）。
      t.string :outcome, null: false
      t.jsonb :response
      t.jsonb :unplaced, null: false, default: []
      t.jsonb :unusable
      t.timestamps
    end
    add_index :ai_audio_transcription_requests, :organization_id, name: "idx_audio_transcription_request_organization"
    add_index :ai_audio_transcription_requests, :batch_ids, using: :gin, name: "idx_audio_transcription_request_batches"
    add_check_constraint :ai_audio_transcription_requests,
      "(outcome = 'answered' AND response IS NOT NULL) OR (outcome = 'unusable' AND unusable IS NOT NULL)",
      name: "ai_audio_transcription_request_outcome"

    add_reference :ai_audio_transcription_batches, :ai_audio_transcription_request,
      foreign_key: { on_delete: :nullify }, index: { name: "idx_audio_transcription_batch_request" }
    # 今の貸し出しで送信を許可した時刻。許可した後に答えを得たかどうかは、上の要求を指しているかで分かる。
    add_column :ai_audio_transcription_batches, :permitted_at, :datetime

    # 素材ごとの解析で、プロバイダーが答えた後に失敗したときの答え（読めなかった答え・保存できなかった結果・
    # 利用枠待ちの前に答えを得た要求の分）。プロバイダーへ送り直さず、ここに残す。
    add_column :ai_audio_analyses, :retained_response, :jsonb
  end
end
