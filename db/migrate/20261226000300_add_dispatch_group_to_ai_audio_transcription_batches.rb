class AddDispatchGroupToAiAudioTranscriptionBatches < ActiveRecord::Migration[8.1]
  # 一括処理の文字起こしは、同じ番号のバッチを1つの要求で送る（番号は submission の中で一意）。
  # Go が決めた組み合わせをここに残し、Go が再起動しても同じ組み合わせで続ける。
  # NULL はドライブ統合型のバッチか、一括処理の計画を待っているバッチ。
  def change
    add_column :ai_audio_transcription_batches, :dispatch_group, :integer
    add_check_constraint :ai_audio_transcription_batches, "dispatch_group > 0", name: "ai_audio_transcription_batch_dispatch_group"
  end
end
