class MoveAudioSplitSettingsToAiUsagePolicies < ActiveRecord::Migration[8.1]
  DEFAULTS = {
    "detection" => "silence", "bitrate_kbps" => 96, "minimum_silence_ms" => 500,
    "noise_db" => -35, "padding_ms" => 150
  }.freeze

  class Policy < ActiveRecord::Base
    self.table_name = "ai_usage_policies"
  end

  class Tenant < ActiveRecord::Base
    self.table_name = "organizations"
  end

  class Setting < ActiveRecord::Base
    self.table_name = "ai_material_tenant_settings"
  end

  def up
    add_column :ai_usage_policies, :audio_split_settings, :jsonb, default: DEFAULTS, null: false
    Policy.reset_column_information
    settings = Setting.pluck(:organization_id, :processing_options).to_h

    # ポリシー内で設定が一致している場合だけ引き継ぎ、異なる場合は標準値に統一する。
    # ポリシーや所属関係は変更しない。
    Policy.find_each do |policy|
      values = Tenant.where(ai_usage_policy_id: policy.id).pluck(:id).map do |id|
        DEFAULTS.merge(settings.fetch(id, {}).slice(*DEFAULTS.keys))
      end.uniq
      policy.update!(audio_split_settings: values.one? ? values.first : DEFAULTS)
    end

    drop_table :ai_material_tenant_settings
  end

  def down
    create_table :ai_material_tenant_settings do |t|
      t.references :organization, null: false, foreign_key: true, index: { unique: true }
      t.jsonb :processing_options, default: {}, null: false
      t.timestamps
    end
    Setting.reset_column_information
    Policy.reset_column_information
    Policy.find_each do |policy|
      next if policy.audio_split_settings == DEFAULTS

      Tenant.where(ai_usage_policy_id: policy.id).pluck(:id).each do |id|
        Setting.create!(organization_id: id, processing_options: policy.audio_split_settings)
      end
    end
    remove_column :ai_usage_policies, :audio_split_settings
  end
end
