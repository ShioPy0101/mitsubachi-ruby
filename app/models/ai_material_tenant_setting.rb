class AiMaterialTenantSetting < ApplicationRecord
  belongs_to :organization

  # 旧クライアントと既存レコードとの互換性のため、保存形式を維持する。
  # 旧停止フラグが付いた組織は、運用者が明示的に利用を許可するまで停止として扱う。
  def materials_allowed?
    processing_options["enabled"] == true && !analysis_paused?
  end

  def materials_allowed=(allowed)
    self.processing_options = processing_options.merge("enabled" => allowed)
    self.analysis_paused = false
  end
end
