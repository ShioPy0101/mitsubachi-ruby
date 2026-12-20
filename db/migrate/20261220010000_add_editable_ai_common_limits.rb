class AddEditableAiCommonLimits < ActiveRecord::Migration[8.1]
  def change
    add_column :ai_system_settings, :max_sources, :integer, null: false, default: 20
    add_column :ai_system_settings, :max_source_duration_ms, :integer, null: false, default: 21_600_000
    add_column :ai_system_settings, :max_segments, :integer, null: false, default: 1_000
    add_column :ai_system_settings, :compression_enabled, :boolean, null: false, default: true
    add_column :ai_system_settings, :compression_threshold_db, :integer, null: false, default: 18
    add_check_constraint :ai_system_settings, "compression_threshold_db BETWEEN 0 AND 80", name: "ai_system_settings_compression_threshold"
    add_check_constraint :ai_system_settings, "max_sources > 0", name: "ai_system_settings_max_sources"
    add_check_constraint :ai_system_settings, "max_source_duration_ms BETWEEN 3600000 AND 43200000", name: "ai_system_settings_max_source_duration"
    add_check_constraint :ai_system_settings, "max_segments BETWEEN 1 AND 1000", name: "ai_system_settings_max_segments"
    add_column :ai_audio_jobs, :split_limits, :jsonb, default: { "max_source_duration_ms" => 21_600_000, "max_segments" => 1_000, "compression_enabled" => true, "compression_threshold_db" => 18 }
    change_column_default :ai_audio_jobs, :split_limits, from: { "max_source_duration_ms" => 21_600_000, "max_segments" => 1_000, "compression_enabled" => true, "compression_threshold_db" => 18 }, to: nil
  end
end
