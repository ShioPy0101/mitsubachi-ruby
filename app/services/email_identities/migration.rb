module EmailIdentities
  # アプリのvalidation/callbackを通さず旧カラムを扱い、将来のモデル変更から移行を分離する。
  # 平文をログや例外に含めない。finalize は書き込み停止中に実行する運用コマンド。
  class Migration
    # [元カラム, HMACカラム, 暗号文カラム(なければnil), 必須か]
    TABLES = {
      "users" => [ "email", "email_digest", "email_ciphertext", true ],
      "email_authentications" => [ "email", "email_digest", nil, true ],
      "organization_invites" => [ "email", "email_digest", "email_ciphertext", false ],
      "user_email_changes" => [ "new_email", "new_email_digest", nil, true ]
    }.freeze

    def backfill!
      EmailIdentityKey.setup!
      TABLES.each do |table, (source, target, encrypted, required)|
        next unless ApplicationRecord.connection.column_exists?(table, source)

        model(table).find_each do |row|
          row.with_lock do
            next if row[source].blank? && !required
            next if row[source].nil? && row[target].present? && (encrypted.nil? || row[encrypted].present?)
            raise "Missing legacy email: #{table} id=#{row.id}" if row[source].blank?

            expected = Digest.call(row[source])
            if row[target].present? && row[target] != expected
              raise "Email digest mismatch: #{table} id=#{row.id}"
            end
            if encrypted && row[encrypted].present? && Encryption.decrypt(row[encrypted]) != Digest.normalize(row[source])
              raise "Email ciphertext mismatch: #{table} id=#{row.id}"
            end

            changes = {}
            changes[target] = expected if row[target].nil?
            changes[encrypted] = Encryption.encrypt(row[source]) if encrypted && row[encrypted].blank?
            row.update_columns(changes) if changes.any?
          end
        end
      end
      verify!
    end

    # HMAC・暗号文・残っている元データを相互に照合する。暗号文は復号してHMACを再計算する。
    def verify!
      EmailIdentityKey.verify_all!
      TABLES.each do |table, (source, target, encrypted, required)|
        model(table).find_each do |row|
          source_value = row.has_attribute?(source) ? row[source] : nil
          if (required && row[target].blank?) ||
              (row[target].present? && !row[target].match?(/\A[0-9a-f]{64}\z/)) ||
              (source_value.present? && row[target] != Digest.call(source_value))
            raise "Email digest verification failed: #{table} id=#{row.id}"
          end
          next unless encrypted

          if row[target].present? != row[encrypted].present? ||
              (row[encrypted].present? && Digest.call(decrypt_for_verification(table, row, encrypted)) != row[target])
            raise "Email ciphertext verification failed: #{table} id=#{row.id}"
          end
        end
      end
      true
    end

    # 全テーブルを排他ロックし、検証と削除の間に旧workerが書き込む競合を防ぐ。
    # 元データは全件検証に成功したtransactionでのみ消去し、旧カラムとそのindexも削除する。
    def finalize!
      ApplicationRecord.transaction do
        connection = ApplicationRecord.connection
        connection.execute("LOCK TABLE users, email_authentications, organization_invites, user_email_changes IN ACCESS EXCLUSIVE MODE")
        verify!
        TABLES.each do |table, (source, target, encrypted, required)|
          connection.change_column_null(table, encrypted, false) if required && encrypted
          connection.change_column_null(table, target, false) if required
          connection.remove_column(table, source) if connection.column_exists?(table, source)
        end
      end
    end

    private

    def decrypt_for_verification(table, row, column)
      Encryption.decrypt(row[column])
    rescue Encryption::DecryptionError
      raise "Email ciphertext could not be decrypted: #{table} id=#{row.id}"
    end

    def model(table)
      Class.new(ApplicationRecord) do
        self.table_name = table
        self.inheritance_column = :_disabled
      end
    end
  end
end
