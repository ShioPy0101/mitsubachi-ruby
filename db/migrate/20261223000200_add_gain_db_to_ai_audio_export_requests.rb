class AddGainDbToAiAudioExportRequests < ActiveRecord::Migration[8.1]
  # 再生画面の「音量を自動調整」をダウンロードにも掛ける倍率（dB）。音声ファイル全体の最大振幅から求めた
  # 1 つの値を、切り出す全区間に同じように掛ける。0 は元の音量のまま。最大振幅が目標より大きい録音では負（小さくする）。
  def change
    add_column :ai_audio_export_requests, :gain_db, :float, null: false, default: 0
    add_check_constraint :ai_audio_export_requests, "gain_db >= -30 AND gain_db <= 30", name: "ai_audio_export_request_gain"
  end
end
