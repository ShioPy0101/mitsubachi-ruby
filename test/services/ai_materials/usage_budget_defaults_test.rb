require "test_helper"

class AiMaterialsUsageBudgetDefaultsTest < ActiveSupport::TestCase
  test "初期値はGeminiの無料枠で1日に処理できる上限で、組織の設定値があればそれを使う" do
    defaults = AiMaterials::UsageBudget.limits(nil)
    assert_equal 200, defaults.fetch("summary_daily_requests")
    assert_equal 6_200, defaults.fetch("summary_monthly_requests")
    assert_equal 300 * 3_599_000, defaults.fetch("cloud_audio_daily_ms")
    assert_equal 300 * 3_599_000 * 31, defaults.fetch("cloud_audio_monthly_ms")
    defaults.each do |key, value|
      assert_operator value, :<=, AiMaterials::UsageBudget::MAXIMUMS.fetch(key), key
    end

    setting = AiMaterialTenantSetting.new(summary_daily_requests: 5)
    assert_equal 5, AiMaterials::UsageBudget.limits(setting).fetch("summary_daily_requests")
    assert_equal 6_200, AiMaterials::UsageBudget.limits(setting).fetch("summary_monthly_requests")
  end
end
