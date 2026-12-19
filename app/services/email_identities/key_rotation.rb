module EmailIdentities
  # 鍵のローテーション・紛失時の復旧。通常の起動・リクエスト処理からは呼ばず、
  # 運用担当者が rake タスクで明示的に実行する。平文・鍵をログや例外に含めない。
  class KeyRotation
    LOCKED_TABLES = "email_identity_keys, users, organization_invites, email_authentications, user_email_changes".freeze

    # AES鍵の変更。全プロセスに新鍵（EMAIL_ENCRYPTION_KEY）と旧鍵（EMAIL_ENCRYPTION_PREVIOUS_KEYS）を
    # 配布した後で実行する。旧鍵でだけ復号できる暗号文を、HMACと照合してから新鍵で再暗号化する。
    def reencrypt!
      count = 0
      locked_transaction do
        EmailIdentityKey.verify!
        EmailIdentityKey.verify_encryption!
        encrypted_rows.each do |row|
          next if Encryption.current_key?(row.email_ciphertext)

          email = decrypt!(row)
          raise "Email ciphertext does not match its digest: #{row.class.table_name} id=#{row.id}" unless Digest.call(email) == row.email_digest

          row.update_columns(email_ciphertext: Encryption.encrypt(email))
          count += 1
        end
        key_row = EmailIdentityKey.find(1)
        unless Encryption.current_key?(key_row.encryption_check)
          key_row.update_columns(encryption_check: Encryption.encrypt(EmailIdentityKey::ENCRYPTION_CHECK_VALUE))
        end
        encrypted_rows.each do |row|
          raise "Email ciphertext still uses a previous key: #{row.class.table_name} id=#{row.id}" unless Encryption.current_key?(row.email_ciphertext)
        end
      end
      count
    end

    # HMAC鍵の変更・紛失時の復旧。旧HMAC鍵は不要で、暗号文を復号して新鍵でHMACを作り直す。
    # 書き込みを止めた保守時間に実行し、成功後に全プロセスの EMAIL_IDENTITY_HMAC_KEY を新鍵へ切り替える。
    # 平文を持たない未使用Magic Linkと進行中のメール変更は再計算できないため失効させる。
    def rebuild_digests!(new_key:)
      new_key = Digest.validate_key!(new_key)
      count = 0
      locked_transaction do
        EmailIdentityKey.verify_encryption!
        now = Time.current
        # 全件を復号できることを先に確認し、途中で失敗した場合は何も書き換えない。
        rebuilt = encrypted_rows.map { |row| [ row, Digest.call(decrypt!(row), key: new_key) ] }
        rebuilt.each do |row, digest|
          row.update_columns(email_digest: digest)
          count += 1
        end
        EmailAuthentication.where(used_at: nil).where("expires_at > ?", now).update_all(expires_at: now, recipient_ciphertext: nil)
        UserEmailChange.active.update_all(cancelled_at: now, delivery_addresses_ciphertext: nil)
        EmailIdentityKey.find(1).update_columns(fingerprint: Digest.fingerprint(key: new_key))
      end
      count
    end

    private

    def locked_transaction(&block)
      ApplicationRecord.transaction do
        ApplicationRecord.connection.execute("LOCK TABLE #{LOCKED_TABLES} IN ACCESS EXCLUSIVE MODE")
        block.call
      end
    end

    def encrypted_rows
      User.order(:id).to_a + OrganizationInvite.where.not(email_digest: nil).order(:id).to_a
    end

    def decrypt!(row)
      Encryption.decrypt(row.email_ciphertext)
    rescue Encryption::DecryptionError
      raise "Email ciphertext could not be decrypted: #{row.class.table_name} id=#{row.id}"
    end
  end
end
