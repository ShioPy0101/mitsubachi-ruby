require "test_helper"

module AiMaterials
  class AccessPolicyTest < ActiveSupport::TestCase
    setup do
      @user = users(:one)
      @organization = organizations(:one)
      @membership = @user.active_membership_for(@organization)
      @tenant_settings = @organization.create_ai_material_tenant_setting!
      %w[ai_material_management audio_material_upload audio_auto_split audio_transcription].each do |key|
        flag = FeatureFlag.find_or_create_by!(key: key)
        @organization.organization_feature_flags.create!(feature_flag: flag, enabled: true)
      end
      @member_settings = @membership.create_ai_material_membership_setting!(
        enabled: true, can_upload: true, can_split: true, can_analyze: true
      )
    end

    test "別組織の所属に設定が引き継がれない" do
      other = organizations(:two)
      %w[ai_material_management audio_material_upload].each do |key|
        other.organization_feature_flags.create!(feature_flag: FeatureFlag.find_by!(key: key), enabled: true)
      end
      @user.organization_memberships.create!(organization: other, status: :active, role: :member)

      assert policy(@organization).allowed?(:upload)
      assert_not policy(other).allowed?(:upload)
    end

    test "解析を停止してもアップロードと分割は許可する" do
      @tenant_settings.update!(analysis_paused: true)

      assert_not policy(@organization.reload).allowed?(:analyze)
      assert policy(@organization).allowed?(:upload)
      assert policy(@organization).allowed?(:split)
    end

    test "無効な設定や停止中の所属では操作を拒否する" do
      flag = FeatureFlag.find_by!(key: "ai_material_management")
      flag.update!(emergency_disabled: true)
      assert_not policy(@organization.reload).allowed?(:view)

      flag.update!(emergency_disabled: false)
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
