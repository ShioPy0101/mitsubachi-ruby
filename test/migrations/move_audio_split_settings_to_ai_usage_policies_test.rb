require "test_helper"
require Rails.root.join("db/migrate/20261220010400_move_audio_split_settings_to_ai_usage_policies")

class MoveAudioSplitSettingsToAiUsagePoliciesTest < ActiveSupport::TestCase
  test "設定が異なるポリシーは標準値に統一し一致する値を引き継ぐ" do
    migration = MoveAudioSplitSettingsToAiUsagePolicies.new
    default = ai_usage_policies(:browser)
    whisper = ai_usage_policies(:whisper)
    default.update!(usage_limits_enabled: true, summary_daily_requests: 20)
    first, second = organizations(:one), organizations(:two)
    first.update!(ai_usage_policy: default)
    second.update!(ai_usage_policy: default)
    third = Organization.create!(name: "Same audio tuning", ai_usage_policy: whisper)
    fourth = Organization.create!(name: "Same audio tuning 2", ai_usage_policy: whisper)
    policy_count = AiUsagePolicy.count

    migration.down
    settings = MoveAudioSplitSettingsToAiUsagePolicies::Setting
    [ first, third, fourth ].each do |organization|
      settings.create!(organization_id: organization.id, processing_options: { "detection" => "browser_vad", "noise_db" => -40 })
    end

    migration.up
    AiUsagePolicy.reset_column_information

    assert_equal policy_count, AiUsagePolicy.count
    assert_equal default.id, AiUsagePolicy.default!.id
    assert_equal [ default.id, default.id, whisper.id, whisper.id ],
      [ first, second, third, fourth ].map { |organization| organization.reload.ai_usage_policy_id }
    assert_equal AiMaterials::ProcessingOptions::SPLIT_DEFAULTS, default.reload.audio_split_settings
    assert_equal 20, default.summary_daily_requests
    assert default.usage_limits_enabled?
    assert_equal "browser_vad", whisper.reload.audio_split_settings.fetch("detection")
    assert_equal(-40, whisper.audio_split_settings.fetch("noise_db"))
    assert_not ActiveRecord::Base.connection.table_exists?(:ai_material_tenant_settings)
  ensure
    AiUsagePolicy.reset_column_information
  end
end
