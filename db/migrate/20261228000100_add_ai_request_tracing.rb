# AI処理の追跡に使う列。
#
# ai_audit_events の details には、外部へ送った本文と生の応答（数MBになり得る）が入る。一覧と検索のたびに
# それを読まないよう、本文を除いた写しを生成列に持つ。Go と Rails の両方がこの表に書くので、書き込む側の
# 変更や trigger ではなく生成列にする。既存の行も同じ式で埋まり、記録されていない値を作ることはない。
#
# 生成列の追加は表を書き換え、その間は書き込みを待たせる。
class AddAiRequestTracing < ActiveRecord::Migration[8.1]
  # AnalysisWorker#provider_post_metadata が残す POST の上限と同じ数。
  MAX_CALLS = 8

  def up
    change_table :ai_audit_events, bulk: true do |t|
      t.virtual :gateway_request_id, type: :string, stored: true,
        as: "COALESCE(details ->> 'gateway_request_id', details #>> '{provider_posts,0,gateway_request_id}')"
      t.virtual :provider_calls, type: :jsonb, stored: true, as: provider_calls_sql
      t.virtual :outline, type: :jsonb, stored: true,
        as: "CASE WHEN details ? 'provider_posts' OR details ? 'provider_response' THEN details - 'provider_posts' - 'provider_response' END"
    end
    add_index :ai_audit_events, [ :audio_job_id, :id ], name: "idx_ai_audit_job"
    add_index :ai_audit_events, :gateway_request_id, name: "idx_ai_audit_gateway_request", where: "gateway_request_id IS NOT NULL"

    add_column :ai_audio_transcription_requests, :exchange, :jsonb
    add_index :ai_audio_transcription_requests, :gateway_request_id, name: "idx_audio_transcription_request_gateway"
    add_index :ai_audio_transcription_requests, [ :created_at, :id ], name: "idx_audio_transcription_request_time"

    add_column :ai_audio_submissions, :requested_settings, :jsonb
    add_column :ai_audio_submissions, :policy_snapshot, :jsonb

    outline_saved_answers
  end

  def down
    remove_column :ai_audio_submissions, :policy_snapshot
    remove_column :ai_audio_submissions, :requested_settings
    remove_index :ai_audio_transcription_requests, name: "idx_audio_transcription_request_time"
    remove_index :ai_audio_transcription_requests, name: "idx_audio_transcription_request_gateway"
    remove_column :ai_audio_transcription_requests, :exchange
    remove_index :ai_audit_events, name: "idx_ai_audit_gateway_request"
    remove_index :ai_audit_events, name: "idx_ai_audit_job"
    change_table :ai_audit_events, bulk: true do |t|
      t.remove :outline, :provider_calls, :gateway_request_id
    end
  end

  private

  # provider_posts の各要素から、送信本文と応答を除いたもの。生成列では副問い合わせが使えないので、位置ごとに並べる。
  def provider_calls_sql
    calls = Array.new(MAX_CALLS) do |index|
      post = "(details -> 'provider_posts' -> #{index})"
      "CASE WHEN jsonb_typeof(#{post}) = 'object' THEN '[]'::jsonb || (#{post} - 'body' - 'response') ELSE '[]'::jsonb END"
    end
    "CASE WHEN details ? 'provider_posts' THEN #{calls.join(' || ')} END"
  end

  # 保存済みの「使えなかった応答」から、応答に書かれている状態とトークン数を写す。応答に無い値は入れない。
  # 送信時刻や Gateway の検証理由はどこにも残っていないので、空のままにする。
  def outline_saved_answers
    ids = select_values("SELECT id FROM ai_audio_transcription_requests WHERE outcome = 'unusable' ORDER BY id")
    ids.each do |id|
      row = select_one("SELECT unusable ->> 'body' AS body, unusable ->> 'failure_code' AS code, (unusable ->> 'provider_status')::int AS status " \
        "FROM ai_audio_transcription_requests WHERE id = #{Integer(id)}")
      answer = begin
        JSON.parse(row["body"].to_s)
      rescue JSON::ParserError
        nil
      end
      answer = {} unless answer.is_a?(Hash)
      usage = answer["usage"].is_a?(Hash) ? answer["usage"] : {}
      exchange = { provider_status: row["status"], failure_code: row["code"],
        provider_state: (answer["status"] if answer["status"].is_a?(String) && answer["status"].match?(/\A[A-Za-z_]{1,64}\z/)),
        input_tokens: (usage["total_input_tokens"] if usage["total_input_tokens"].is_a?(Integer)),
        output_tokens: (usage["total_output_tokens"] if usage["total_output_tokens"].is_a?(Integer)) }.compact
      execute("UPDATE ai_audio_transcription_requests SET exchange = #{quote(exchange.to_json)}::jsonb WHERE id = #{Integer(id)}")
    end
  end
end
