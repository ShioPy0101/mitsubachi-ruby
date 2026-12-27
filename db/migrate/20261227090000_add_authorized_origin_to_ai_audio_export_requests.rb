# 音声区間のダウンロードは、生成側（Go）が引き取った時点でファイルアクセス履歴に残す。その要求は Go からの
# 内部通信で利用者の接続元を持たないので、ダウンロードを許可したときの接続元をここで引き継ぐ。
# 行は引き取りと同時に消え、使われなかった行も期限の後に消えるので、接続元が長く残ることはない。
class AddAuthorizedOriginToAiAudioExportRequests < ActiveRecord::Migration[8.1]
  def change
    change_table :ai_audio_export_requests, bulk: true do |t|
      t.string :authorized_ip_address
      t.text :authorized_user_agent
      t.string :authorized_request_id
    end
  end
end
