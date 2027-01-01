# 既存の elapsed_ms と effective_throughput_bytes_per_second は、待ち時間なども含む値として定義を変えずに残す。
# NULL は計測していない（この項目を送らない画面からの）セッションで、0 と区別する。
class AddTransferAndEncodingMsToUploadMetrics < ActiveRecord::Migration[8.1]
  def change
    add_column :upload_metrics, :transfer_ms, :bigint
    add_column :upload_metrics, :encoding_ms, :bigint
  end
end
