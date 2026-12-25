class AddStorageLimitToAiUsagePolicies < ActiveRecord::Migration[8.1]
  # テナントごとの保存容量の論理的な上限。NULL は無制限、0 は保存不可。既存のポリシーは無制限のまま。
  # 物理ストレージを割り当てるものではないので、上限の合計は制限しない。
  def change
    add_column :ai_usage_policies, :storage_limit_bytes, :bigint
    add_check_constraint :ai_usage_policies, "storage_limit_bytes IS NULL OR storage_limit_bytes >= 0",
      name: "ai_usage_policies_storage_limit_bytes_non_negative"
  end
end
