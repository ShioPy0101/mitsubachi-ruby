class AddOfflineTranscriptsAllowedToOrganizations < ActiveRecord::Migration[8.1]
  def change
    # 端末に保存すると組織の管理が及びにくくなるので、許可するまで保存させない。
    add_column :organizations, :offline_transcripts_allowed, :boolean, null: false, default: false
  end
end
