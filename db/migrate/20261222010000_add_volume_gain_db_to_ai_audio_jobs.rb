class AddVolumeGainDbToAiAudioJobs < ActiveRecord::Migration[8.1]
  # 音量を揃えたジョブの利得（dB）。発話検出・素材・文字起こしが同じ値で元音声を読む。
  # 揃えないジョブ（従来のジョブを含む）は NULL。
  def change
    add_column :ai_audio_jobs, :volume_gain_db, :float
  end
end
