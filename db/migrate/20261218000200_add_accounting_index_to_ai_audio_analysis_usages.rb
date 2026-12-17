# 組織・処理ごとの期間の合計（上限の判定）に合う部分インデックス。数える状態の行だけを持つ。
class AddAccountingIndexToAiAudioAnalysisUsages < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    add_index :ai_audio_analysis_usages, "organization_id, operation, (COALESCE(admitted_at, created_at))",
      name: "idx_ai_usage_org_operation_accounting", where: "state IN ('reserved', 'consumed', 'unknown')",
      algorithm: :concurrently, if_not_exists: true
  end
end
