class AddRecognitionAudioSpeed < ActiveRecord::Migration[8.1]
  def change
    add_column :ai_system_settings, :audio_speed, :decimal, precision: 3, scale: 2, null: false, default: 1.0
    add_check_constraint :ai_system_settings, "audio_speed BETWEEN 1.0 AND 2.0", name: "ai_system_settings_audio_speed"
  end
end
