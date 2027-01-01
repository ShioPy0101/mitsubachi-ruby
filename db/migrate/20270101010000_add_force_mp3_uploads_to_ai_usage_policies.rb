class AddForceMp3UploadsToAiUsagePolicies < ActiveRecord::Migration[8.1]
  def change
    add_column :ai_usage_policies, :force_mp3_uploads, :boolean, default: false, null: false
  end
end
