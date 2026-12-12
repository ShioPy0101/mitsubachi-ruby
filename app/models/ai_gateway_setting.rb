class AiGatewaySetting < ApplicationRecord
  self.table_name = "ai_gateway_settings"
  MAXIMUM = 2_147_483_647

  def self.available?
    connection.data_source_exists?(table_name)
  end
end
