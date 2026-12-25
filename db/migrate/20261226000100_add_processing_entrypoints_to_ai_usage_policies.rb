class AddProcessingEntrypointsToAiUsagePolicies < ActiveRecord::Migration[8.1]
  # AI素材整理の入口（ドライブ統合型・一括処理型）を個別に許可する。2つは排他ではないので列を分ける。
  # 既存のポリシーは従来どおりドライブ統合型だけを使えるようにし、一括処理型は管理者が有効にするまで無効とする。
  #
  # 一括処理型の上限と集約の値はコードに埋め込まず、ポリシーの列に置いて管理画面から変更する。
  # - batch_daily_submission_limit: テナント単位の1日の実行回数。NULL は上限なし、0 は実行不可。
  # - batch_max_sources: 1回の一括処理に含められる音声の数。
  # - batch_request_max_audio_ms / batch_request_max_recordings: 文字起こし1リクエストにまとめる長さと録音数。
  # - batch_preparation_timeout_ms: 前処理に進展がないとき、残りの素材を待つのをやめるまでの時間。
  def change
    change_table :ai_usage_policies, bulk: true do |t|
      t.boolean :drive_processing_enabled, null: false, default: true
      t.boolean :batch_processing_enabled, null: false, default: false
      t.integer :batch_daily_submission_limit
      t.integer :batch_max_sources, null: false, default: 20
      t.integer :batch_request_max_audio_ms, null: false, default: 3_599_000
      t.integer :batch_request_max_recordings, null: false, default: 20
      t.integer :batch_preparation_timeout_ms, null: false, default: 3_600_000
    end
    add_check_constraint :ai_usage_policies, "batch_daily_submission_limit IS NULL OR batch_daily_submission_limit >= 0",
      name: "ai_usage_policies_batch_daily_submission_limit_non_negative"
    add_check_constraint :ai_usage_policies,
      "batch_max_sources > 0 AND batch_request_max_audio_ms > 0 AND batch_request_max_recordings > 0 AND batch_preparation_timeout_ms > 0",
      name: "ai_usage_policies_batch_settings_positive"
  end
end
