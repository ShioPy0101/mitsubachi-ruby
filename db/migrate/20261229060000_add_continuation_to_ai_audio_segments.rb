class AddContinuationToAiAudioSegments < ActiveRecord::Migration[8.1]
  # may_continue・silence_before_ms: 候補の区間と直前の候補の間を、全体補正に尋ねるか（Go が決める）と、その無音の長さ。
  # 候補を経ない区間と、録音の最初の区間は NULL。
  #
  # merged_from_id: 候補の結合で付け替えた利用量の、元の解析。同じ解析の試行を数えるとき（再試行の上限、後の試行との
  # 重複）に、別の候補の1回目を同じ素材の再試行と取り違えないために残す。元の行は消えるので外部キーは張らない。
  def change
    add_column :ai_audio_segments, :may_continue, :boolean
    add_column :ai_audio_segments, :silence_before_ms, :bigint
    add_column :ai_audio_analysis_usages, :merged_from_id, :bigint
  end
end
