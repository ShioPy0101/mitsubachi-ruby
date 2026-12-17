# 組織ごとの音声処理の調整値（processing_options の検出方式・ビットレートなど）を持つ。
# 利用許可・文字起こし方式・利用量の上限は AiUsagePolicy が持つ。
class AiMaterialTenantSetting < ApplicationRecord
  # ポリシーへ移した旧列。次のリリースで削除するので、稼働中のサーバーが読み書きしないようにする。
  self.ignored_columns += %w[
    analysis_paused cloud_transcription_provider
    cloud_audio_daily_ms cloud_audio_monthly_ms summary_daily_requests summary_monthly_requests
  ]

  belongs_to :organization
end
