require "test_helper"

module AiMaterials
  class AccessPolicyTest < ActiveSupport::TestCase
    setup do
      @user = users(:one)
      @organization = organizations(:one)
      @membership = @user.active_membership_for(@organization)
      @tenant_settings = @organization.create_ai_material_tenant_setting!(processing_options: { "enabled" => true })
    end

    test "有効な所属はシステム管理者を含めて組織設定を使う" do
      assert policy(@organization).enabled?

      other = organizations(:two)
      assert_not policy(other).enabled?

      @user.update!(role: :system_admin)
      other.create_ai_material_tenant_setting!(materials_allowed: true)
      assert_not policy(other.reload).enabled?

      @user.organization_memberships.create!(organization: other, status: :active, role: :member)
      assert policy(other).enabled?
    end

    test "旧停止フラグが付いた組織は明示的に再許可するまで利用できない" do
      @tenant_settings.update!(analysis_paused: true)
      assert_not policy(@organization.reload).enabled?

      @tenant_settings.update!(materials_allowed: true)
      assert policy(@organization.reload).enabled?
    end

    test "無効な組織設定、停止中の所属、停止中の利用者を拒否する" do
      @tenant_settings.update!(materials_allowed: false)
      assert_not policy(@organization.reload).enabled?

      @tenant_settings.update!(materials_allowed: true)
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
