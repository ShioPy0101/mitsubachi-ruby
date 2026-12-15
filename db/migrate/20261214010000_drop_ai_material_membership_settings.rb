class DropAiMaterialMembershipSettings < ActiveRecord::Migration[8.1]
  def up
    drop_table :ai_material_membership_settings
  end

  def down
    raise ActiveRecord::IrreversibleMigration, "Previous member permissions must be restored from a database backup"
  end
end
