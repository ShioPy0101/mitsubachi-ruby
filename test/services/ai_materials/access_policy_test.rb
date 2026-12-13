require "test_helper"

module AiMaterials
  class AccessPolicyTest < ActiveSupport::TestCase
    setup do
      @user = users(:one)
      @organization = organizations(:one)
      @membership = @user.active_membership_for(@organization)
      @tenant_settings = @organization.create_ai_material_tenant_setting!(processing_options: { "enabled" => true })
      @member_settings = @membership.create_ai_material_membership_setting!(
        enabled: true, can_upload: true, can_split: true, can_analyze: true
      )
    end

    test "別組織の所属に設定が引き継がれない" do
      other = organizations(:two)
      other.create_ai_material_tenant_setting!(processing_options: { "enabled" => true })
      @user.organization_memberships.create!(organization: other, status: :active, role: :member)

      assert policy(@organization).allowed?(:upload)
      assert_not policy(other).allowed?(:upload)
    end

    test "旧停止フラグが付いた組織は明示的に再許可するまで利用できない" do
      @tenant_settings.update!(analysis_paused: true)

      assert_not policy(@organization.reload).allowed?(:analyze)
      assert_not policy(@organization).allowed?(:upload)
      assert_not policy(@organization).allowed?(:split)

      @tenant_settings.update!(materials_allowed: true)
      assert policy(@organization.reload).allowed?(:upload)
      assert policy(@organization).allowed?(:analyze)
    end

    test "無効な設定や停止中の所属では操作を拒否する" do
      @tenant_settings.update!(processing_options: { "enabled" => false })
      assert_not policy(@organization.reload).allowed?(:view)

      @tenant_settings.update!(processing_options: { "enabled" => true })
      @member_settings.update!(can_upload: false)
      assert_not policy(@organization.reload).allowed?(:upload)
      assert policy(@organization).allowed?(:view)

      @membership.update!(status: :suspended)
      assert_not policy(@organization).allowed?(:view)
    end

    private

    def policy(organization)
      AccessPolicy.new(user: @user, organization:)
    end
  end
end
