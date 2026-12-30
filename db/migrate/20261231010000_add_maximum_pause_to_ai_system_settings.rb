class AddMaximumPauseToAiSystemSettings < ActiveRecord::Migration[8.1]
  # 文字起こしに送る音声で、離れた範囲の間に入れる無音の上限（ミリ秒）。
  def change
    add_column :ai_system_settings, :maximum_pause_ms, :integer, null: false, default: 1_000
    add_check_constraint :ai_system_settings, "maximum_pause_ms BETWEEN 250 AND 1000", name: "ai_system_settings_maximum_pause"
  end
end
