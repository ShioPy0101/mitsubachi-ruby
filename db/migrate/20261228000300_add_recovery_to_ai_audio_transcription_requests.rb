class AddRecoveryToAiAudioTranscriptionRequests < ActiveRecord::Migration[8.1]
  # 応答から除いた異常反復と、バッチごとの採用の結果（AiMaterials::TranscriptRecovery）。受け取った応答は response と
  # raw_answer に変えずに残るので、加工の記録はそれと混ざらない列に持つ。何も除かず、途中で終わってもいない応答では NULL。
  # 過去の行は判定していないので、NULL のままにする。
  def change
    add_column :ai_audio_transcription_requests, :recovery, :jsonb
  end
end
