# テナントの利用枠（組織の上限）で待っているものと、提供元の利用枠で待っているものを分ける。
# ポリシーの上限を緩めたときに、前者だけをすぐ再評価するため。既存の待機は false（提供元の扱い）のまま
# 期限まで待つので、挙動は変わらない。
class AddAllocationWaitToAiAudioWork < ActiveRecord::Migration[8.1]
  def change
    add_column :ai_audio_analyses, :allocation_wait, :boolean, null: false, default: false
    add_column :ai_audio_transcription_batches, :allocation_wait, :boolean, null: false, default: false
  end
end
