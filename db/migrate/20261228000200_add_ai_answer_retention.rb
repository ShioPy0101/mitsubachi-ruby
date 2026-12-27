# 採用した文字起こしの生の応答（ファイル）の控えと、本文だけを期限で消す処理のための索引。
class AddAiAnswerRetention < ActiveRecord::Migration[8.1]
  STATE = /\A[A-Za-z_]{1,64}\z/

  def up
    # 応答そのものは FILE_STORAGE_ROOT に gzip で置き、ここには置き場所・大きさ・SHA-256 だけを持つ。
    add_column :ai_audio_transcription_requests, :raw_answer, :jsonb
    # まだ本文を持つ行だけ。消し終えた行は索引から外れるので、毎回の掃除が過去の全件を読まない。
    add_index :ai_audit_events, :id, name: "idx_ai_audit_retained_content",
      where: "outline IS NOT NULL AND NOT (outline ? 'content_expired_at')"
    observe_refused_answers
  end

  def down
    remove_index :ai_audit_events, name: "idx_ai_audit_retained_content"
    remove_column :ai_audio_transcription_requests, :raw_answer
  end

  private

  # 保存済みの「使えなかった応答」（文章系）に書かれている状態を、一覧で読める場所に写す。本文を消した後にも残る。
  # 状態の無い応答では、無かったことを残す。読めない応答には何も足さない。
  def observe_refused_answers
    ids = select_values("SELECT id FROM ai_audit_events WHERE event = 'provider_response' AND details ? 'provider_response' ORDER BY id")
    ids.each do |id|
      body = select_value("SELECT details ->> 'provider_response' FROM ai_audit_events WHERE id = #{Integer(id)}")
      answer = begin
        JSON.parse(body.to_s)
      rescue JSON::ParserError
        nil
      end
      next unless answer.is_a?(Hash)

      candidate = answer["candidates"].is_a?(Array) ? answer["candidates"].first : nil
      state = answer["status"] || (candidate["finishReason"] if candidate.is_a?(Hash))
      observed = state.is_a?(String) && state.match?(STATE) ? { provider_state: state } : { provider_state_absent: true }
      execute("UPDATE ai_audit_events SET details = details || #{quote(observed.to_json)}::jsonb WHERE id = #{Integer(id)}")
    end
  end
end
