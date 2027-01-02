# Gateway 自身の計算が失敗したときに渡した内容（文字起こしを含む）を、期限で消すための索引。
# 毎日の処理が ai_audit_events 全体を読まないよう、その内容を持つ行だけを載せる。消した行は索引からも外れる。
class AddComputationRequestIndexToAiAuditEvents < ActiveRecord::Migration[8.1]
  # Go と Rails が書き続けている表なので、書き込みを止めない。
  disable_ddl_transaction!

  def change
    add_index :ai_audit_events, :created_at, name: "idx_ai_audit_computation_request",
      where: "event = 'computation' AND details ? 'request'", algorithm: :concurrently
  end
end
