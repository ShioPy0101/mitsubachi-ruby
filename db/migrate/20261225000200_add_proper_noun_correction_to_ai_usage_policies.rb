class AddProperNounCorrectionToAiUsagePolicies < ActiveRecord::Migration[8.1]
  # 意思決定モデルによる固有名詞補正（駅名）を行うか。既存のポリシーは無効のままにし、システム管理者が有効にする。
  # 補正する対象はクラウド補正の結果なので、クラウド補正なしでは有効にできない。
  def change
    add_column :ai_usage_policies, :proper_noun_correction, :boolean, null: false, default: false
    add_check_constraint :ai_usage_policies, "cloud_correction OR NOT proper_noun_correction",
      name: "ai_usage_policies_proper_nouns_need_correction"
  end
end
