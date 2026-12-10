class AiDevkitGatewaySetting < ApplicationRecord
  self.table_name = "ai_devkit_gateway_settings"
  MAXIMUM = 2_147_483_647

  def self.available?
    Rails.env.local? && ENV["MITSUBACHI_RUNTIME_ROOT"].present? && connection.data_source_exists?(table_name)
  end
end
