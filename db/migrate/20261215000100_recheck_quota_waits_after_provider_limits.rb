# Batches waiting on a limit the Gateway no longer has (the estimated monthly
# cost, the daily audio time) could be held until the next month. Make them
# claimable now: the worker asks the Gateway again before sending anything,
# and a quota that is still used up sets a new recovery time. Attempts are
# unchanged, and no batch is sent twice.
class RecheckQuotaWaitsAfterProviderLimits < ActiveRecord::Migration[8.1]
  def up
    execute <<~SQL
      UPDATE ai_audio_transcription_batches
      SET available_at = now(), updated_at = now()
      WHERE state = 'quota_waiting' AND available_at > now()
    SQL
  end

  def down
    # Nothing to restore: the old recovery times only reflected removed limits.
  end
end
