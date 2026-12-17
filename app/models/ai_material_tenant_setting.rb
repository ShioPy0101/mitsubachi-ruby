# 組織ごとの音声処理の調整値（processing_options の検出方式・ビットレートなど）を持つ。
# 利用許可・文字起こし方式・利用量の上限は AiUsagePolicy が持つ。
class AiMaterialTenantSetting < ApplicationRecord
  belongs_to :organization
end
