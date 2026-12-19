# AI認識用の範囲。素材（区間ファイル）のうち文字起こしに送る部分で、素材の先頭からの ms の [開始, 終了] の配列。
# 素材出力用の区間（start_ms, end_ms）とは別に、同じ発話検出から Go が作る。無い区間（既存のもの、
# 古い Go が作ったもの）は素材全体を送る。
class AddRecognitionRangesToAiAudioSegments < ActiveRecord::Migration[8.1]
  def change
    add_column :ai_audio_segments, :recognition_ranges, :jsonb
  end
end
