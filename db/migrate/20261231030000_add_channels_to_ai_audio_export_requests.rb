class AddChannelsToAiAudioExportRequests < ActiveRecord::Migration[8.1]
  # ダウンロードする音声のチャンネル構成（channel_output）と、その元にする側（channel_use）。
  # 既定は元の構成のままで、列ができる前に発行したものと、項目を送らない画面はこれまでどおりになる。
  def change
    add_column :ai_audio_export_requests, :channel_output, :string, null: false, default: "source"
    add_column :ai_audio_export_requests, :channel_use, :string, null: false, default: "both"
    add_check_constraint :ai_audio_export_requests,
      "channel_output IN ('source', 'mono', 'stereo') AND channel_use IN ('both', 'left', 'right') AND (channel_output <> 'source' OR channel_use = 'both')",
      name: "ai_audio_export_request_channels"
  end
end
