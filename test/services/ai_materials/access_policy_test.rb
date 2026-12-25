require "test_helper"

module AiMaterials
  class AccessPolicyTest < ActiveSupport::TestCase
    setup do
      @user = users(:one)
      @organization = organizations(:one)
      @membership = @user.active_membership_for(@organization)
      @ai_policy = configure_ai!(@organization, { "enabled" => true })
    end

    test "有効な所属はシステム管理者を含めて組織設定を使う" do
      assert policy(@organization).enabled?

      other = organizations(:two)
      assert_not policy(other).enabled?

      @user.update!(role: :system_admin)
      other.update!(ai_usage_policy: ai_usage_policies(:browser))
      assert_not policy(other.reload).enabled?

      @user.organization_memberships.create!(organization: other, status: :active, role: :member)
      assert policy(other).enabled?
    end

    test "ポリシーの変更は所属する組織にすぐ反映される" do
      @organization.update!(ai_usage_policy: ai_usage_policies(:disabled))
      assert_not policy(@organization.reload).enabled?

      @organization.update!(ai_usage_policy: ai_usage_policies(:whisper))
      assert policy(@organization.reload).enabled?
      assert_equal "cloud", policy(@organization).options.fetch("transcription")

      ai_usage_policies(:whisper).update!(ai_enabled: false)
      assert_not policy(@organization.reload).enabled?
    end

    test "入口を閉じると新しい処理だけを拒み、閲覧と続きの処理は許す" do
      @ai_policy.update!(drive_processing_enabled: false, batch_processing_enabled: true)
      current = policy(@organization.reload)
      assert current.enabled?
      assert_not current.can_start?("drive")
      assert current.can_start?("batch")
      @membership.update!(status: :suspended)
      assert_not policy(@organization.reload).can_start?("batch")
    end

    test "所属ポリシーの音声分割設定が反映される" do
      browser = ai_usage_policies(:browser)
      browser.update!(audio_split_settings: { "detection" => "browser_vad", "noise_db" => -40 })
      @organization.update!(ai_usage_policy: browser)

      assert policy(@organization.reload).enabled?
      assert_equal "browser", policy(@organization).options.fetch("transcription")
      assert_equal "browser_vad", policy(@organization).options.fetch("detection")
      assert_equal(-40, policy(@organization).options.fetch("noise_db"))
    end

    test "無効な組織設定、停止中の所属、停止中の利用者を拒否する" do
      @ai_policy.update!(ai_enabled: false)
      assert_not policy(@organization.reload).enabled?

      @ai_policy.update!(ai_enabled: true)
      @membership.update!(status: :suspended)
      assert_not policy(@organization.reload).enabled?

      @membership.update!(status: :active)
      @user.update!(suspended_at: Time.current)
      assert_not policy(@organization.reload).enabled?
    end

    private

    def policy(organization)
      AccessPolicy.new(user: @user, organization:)
    end
  end
end
