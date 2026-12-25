class AddAutoTaggingToAiUsagePolicies < ActiveRecord::Migration[8.1]
  # AI による自動タグ付与を行うか。既存のポリシーは無効のままにし、システム管理者が有効にする。
  # タグは固有名詞補正の意思決定モデルの呼び出しに相乗りして選ぶので、固有名詞補正なしでは有効にできない。
  def change
    add_column :ai_usage_policies, :auto_tagging, :boolean, null: false, default: false
    add_check_constraint :ai_usage_policies, "proper_noun_correction OR NOT auto_tagging",
      name: "ai_usage_policies_tagging_needs_proper_nouns"
  end
end
