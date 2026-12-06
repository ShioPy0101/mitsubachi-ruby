require "test_helper"
require_relative "../../db/migrate/20261206001500_create_ai_material_access_settings"

class CreateAiMaterialAccessSettingsTest < ActiveSupport::TestCase
  test "adopts existing settings tables without an enabled tenant column" do
    refute ActiveRecord::Base.connection.column_exists?(:ai_material_tenant_settings, :enabled)
    tenant = AiMaterialTenantSetting.create!(organization: organizations(:one), analysis_paused: true)
    member = AiMaterialMembershipSetting.create!(
      organization_membership: organization_memberships(:one_member), enabled: true, can_upload: true
    )

    CreateAiMaterialAccessSettings.new.migrate(:up)

    assert tenant.reload.analysis_paused?
    assert member.reload.can_upload?
  end
end
