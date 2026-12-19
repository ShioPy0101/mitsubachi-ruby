# 鍵そのものは保存せず、既知の値に対する検証データだけを保存する。
# 誤った鍵による検索不能・別identity作成・復号不能な暗号文の書き込みをDB単位で防止する。
# 検証データは明示的なセットアップ（setup_keys / backfill）とローテーションでのみ書き込む。
class EmailIdentityKey < ApplicationRecord
  ENCRYPTION_CHECK_VALUE = "mitsubachi/email-encryption/key-check/v1".freeze

  class << self
    # 検索・照合に使う HMAC 鍵の検証。ログインはこの検証だけに依存する。
    def verify!
      row = find_by(id: 1)
      unless row && ActiveSupport::SecurityUtils.secure_compare(row.fingerprint, EmailIdentities::Digest.fingerprint)
        raise EmailIdentities::Digest::ConfigurationError, "Email identity key mismatch or backfill not initialized"
      end

      row
    end

    # 暗号文を書き込む前と復号結果を返す前の検証。
    def verify_encryption!
      row = find_by(id: 1)
      check = row&.encryption_check
      raise EmailIdentities::Encryption::ConfigurationError, "Email encryption key check is not initialized" if check.blank?

      unless EmailIdentities::Encryption.decrypt(check) == ENCRYPTION_CHECK_VALUE
        raise EmailIdentities::Encryption::ConfigurationError, "Email encryption key mismatch"
      end

      true
    rescue EmailIdentities::Encryption::DecryptionError
      raise EmailIdentities::Encryption::ConfigurationError, "Email encryption key mismatch"
    end

    # identity を書き込む経路（登録・招待・メール変更・移行）は両方の鍵を要求する。
    def verify_all!
      verify!
      verify_encryption!
    end

    # 初回セットアップ。未作成なら検証データを作り、既存なら照合だけを行う。
    # 不一致の検証データは上書きしない。暗号化導入前の行には暗号鍵の検証データだけを追加する。
    def setup!
      transaction do
        row = lock.find_by(id: 1) || create!(id: 1, fingerprint: EmailIdentities::Digest.fingerprint)
        verify!
        row.update!(encryption_check: EmailIdentities::Encryption.encrypt(ENCRYPTION_CHECK_VALUE)) if row.encryption_check.blank?
        verify_encryption!
      end
    end
    alias_method :bind!, :setup!

    # 健康チェック用。例外メッセージや鍵の情報は返さない。
    def status
      {
        hmac: check_status { verify! },
        encryption: check_status { verify_encryption! }
      }
    end

    private

    def check_status
      yield
      "ok"
    rescue EmailIdentities::Digest::ConfigurationError, EmailIdentities::Encryption::ConfigurationError
      "invalid"
    end
  end
end
