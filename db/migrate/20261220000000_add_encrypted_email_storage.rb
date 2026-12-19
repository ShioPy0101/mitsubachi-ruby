# HMAC だけでは鍵の紛失・ローテーション時に identity を再計算できないため、
# 復号可能な AES-256-GCM 暗号文を併せて保存する。平文カラムの扱いは変更しない。
class AddEncryptedEmailStorage < ActiveRecord::Migration[8.1]
  def change
    add_column :email_identity_keys, :encryption_check, :text
    add_column :users, :email_ciphertext, :text
    add_column :organization_invites, :email_ciphertext, :text
  end
end
