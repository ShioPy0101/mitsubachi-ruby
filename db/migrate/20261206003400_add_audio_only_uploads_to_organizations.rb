class AddAudioOnlyUploadsToOrganizations < ActiveRecord::Migration[8.1]
  def change
    add_column :organizations, :audio_only_uploads, :boolean, default: false, null: false
  end
end
