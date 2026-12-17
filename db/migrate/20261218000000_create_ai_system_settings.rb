class CreateAiSystemSettings < ActiveRecord::Migration[8.1]
  def change
    create_table :ai_system_settings do |t|
      t.boolean :singleton, null: false, default: true
      t.bigint :max_source_bytes, null: false, default: 157_286_400
      t.integer :lock_version, null: false, default: 0
      t.timestamps
    end
    add_index :ai_system_settings, :singleton, unique: true
    add_check_constraint :ai_system_settings, "singleton", name: "ai_system_settings_singleton"
    add_check_constraint :ai_system_settings, "max_source_bytes BETWEEN 1048576 AND 524288000", name: "ai_system_settings_max_source_bytes"
  end
end
