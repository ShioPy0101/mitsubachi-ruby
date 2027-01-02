class AddLoginCodeToEmailAuthentications < ActiveRecord::Migration[8.1]
  def change
    add_column :email_authentications, :code_digest, :string
    add_column :email_authentications, :code_attempts, :integer, null: false, default: 0
  end
end
