class AddTextModelTranscriptionToAiAudioAnalyses < ActiveRecord::Migration[8.1]
  # 文章生成モデルが補正した文字起こし（区間単位）。駅名の意思決定で直す前の本文で、システム管理者が履歴で見比べる。
  # この列ができる前の解析や、文章生成モデルの結果がない区間は NULL のままにし、履歴には表示しない。
  def change
    add_column :ai_audio_analyses, :text_model_transcription, :text
  end
end
