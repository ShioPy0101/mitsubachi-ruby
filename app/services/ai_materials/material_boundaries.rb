module AiMaterials
  # 無音で切った候補の境界を、結合するか維持するかに分ける（DB を読まず、副作用もない）。
  #
  # 役割の分担:
  # - どの境界を尋ねるか（元音声の無音の長さ）は Go が決め、may_continue で渡す。しきい値はここに持たない。
  # - 前の放送の続きかどうかは、全体補正が continues_previous で答える。本文の語句からは判断しない。
  # - ここでは、答えを使える境界かを確かめ、素材の長さの上限の中で区間を組む。
  module MaterialBoundaries
    # 結合した素材の最大の長さ。元から長い候補はそのまま残す。
    MAX_MERGED_MS = Limits::BROWSER_SEGMENT_MS

    Side = Data.define(:start_ms, :end_ms, :text, :transcribed)

    module_function

    # 尋ねない理由。nil なら全体補正に尋ねてよい。
    def withheld(left, right, may_continue:, missing:)
      return "not_eligible" unless may_continue
      return "transcription_unavailable" unless left.transcribed && right.transcribed
      return "no_speech" if left.text.blank? || right.text.blank?
      return "transcript_missing" if missing

      "over_limit" if right.end_ms - left.start_ms > MAX_MERGED_MS
    end

    # 結合する境界から、最終的な区間の組を作る。3つ以上に切れた放送は1つにまとまる。
    # 結合を重ねて長さの上限を超えるところでは結合しない。
    #
    # @param intervals [Array<Array(Integer, Integer)>] 候補の区間（順に並び、重ならない）
    # @param merges [Array<Boolean>] 境界ごとに結合するか（区間より1つ少ない）
    # @return [Array(Array<Array<Integer>>, Array<Integer>)] 候補の番号の組と、長さの上限のため結合しなかった境界の番号
    def group(intervals, merges)
      refused = []
      groups = intervals.each_index.with_object([]) do |index, result|
        if index.positive? && merges[index - 1]
          if intervals[index].last - intervals[result.last.first].first <= MAX_MERGED_MS
            result.last << index
            next
          end
          refused << (index - 1)
        end
        result << [ index ]
      end
      [ groups, refused ]
    end
  end
end
