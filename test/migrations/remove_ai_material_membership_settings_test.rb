require "test_helper"
require Rails.root.join("db/migrate/20261214000500_remove_ai_material_membership_settings")

class RemoveAiMaterialMembershipSettingsTest < ActiveSupport::TestCase
  test "所属の旧設定だけを削除し、組織の設定と利用者の監査を保持する" do
    organization = organizations(:one)
    user = users(:one)
    membership = user.active_membership_for(organization)
    settings = organization.create_ai_material_tenant_setting!(processing_options: { "enabled" => true })
    audit = AiAuditEvent.create!(organization: organization, actor_user: user, operation: "transcription", event: "completed")
    connection = ActiveRecord::Base.connection
    connection.create_table(:ai_material_membership_settings, temporary: true) do |t|
      t.bigint :organization_membership_id
      t.boolean :can_split
    end
    connection.execute("INSERT INTO pg_temp.ai_material_membership_settings (organization_membership_id, can_split) VALUES (#{membership.id}, true)")

    RemoveAiMaterialMembershipSettings.new.migrate(:up)

    assert_nil connection.select_value("SELECT to_regclass('pg_temp.ai_material_membership_settings')")
    assert settings.reload.materials_allowed?
    assert membership.reload.active?
    assert_equal user, audit.reload.actor_user
  end
end
