# 調査用に残した AI の送信本文と生の応答を、期限で消す（AiMaterials::ContentRetention）。
class AiContentRetentionJob < ApplicationJob
  queue_as :maintenance

  def perform
    AiMaterials::ContentRetention.new.call
  end
end
