namespace :mitsubachi do
  namespace :email_identities do
    desc "Create key check data once, or verify it (never overwrites a mismatch)"
    task setup_keys: :environment do
      EmailIdentityKey.setup!
      puts "Email HMAC and encryption keys verified"
    end

    desc "Show whether the configured email keys match the stored check data"
    task key_status: :environment do
      status = EmailIdentityKey.status
      puts "hmac=#{status[:hmac]} encryption=#{status[:encryption]}"
      abort "Email key verification failed" unless status.values.all?("ok")
    end

    desc "Re-encrypt emails with EMAIL_ENCRYPTION_KEY (old keys in EMAIL_ENCRYPTION_PREVIOUS_KEYS)"
    task reencrypt: :environment do
      count = EmailIdentities::KeyRotation.new.reencrypt!
      puts "Re-encrypted #{count} email ciphertexts; remove EMAIL_ENCRYPTION_PREVIOUS_KEYS after all processes use the new key"
    end

    desc "Rebuild HMAC digests from ciphertext with NEW_EMAIL_IDENTITY_HMAC_KEY (requires stopped writers)"
    task rebuild_digests: :environment do
      count = EmailIdentities::KeyRotation.new.rebuild_digests!(new_key: ENV["NEW_EMAIL_IDENTITY_HMAC_KEY"])
      puts "Rebuilt #{count} email digests; set EMAIL_IDENTITY_HMAC_KEY to the new key on every process before restarting"
    end

    desc "Backfill email HMAC digests and ciphertext without deleting source data"
    task backfill: :environment do
      EmailIdentities::Migration.new.backfill!
      puts "Email digest backfill and verification succeeded"
    end

    desc "Verify all email digests against remaining source data"
    task verify: :environment do
      EmailIdentities::Migration.new.verify!
      puts "Email digest verification succeeded"
    end

    desc "Redact email addresses in existing structured audit and system logs"
    task scrub_logs: :environment do
      EmailIdentities::ScrubLogs.new.call
      puts "Historical log email redaction succeeded"
    end

    desc "After verification, erase legacy email values (requires stopped writers)"
    task finalize: :environment do
      EmailIdentities::Migration.new.finalize!
      puts "Legacy email values erased; plaintext writes now prohibited"
    end
  end
end
