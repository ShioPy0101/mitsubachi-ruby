module AiMaterials
  # 素材の境目で、語がどちらの素材のものか時刻では決められない所を見つけ、全体補正の答えに従って語を移す。
  #
  # 文字起こしに送る音声では、離れた範囲の間に短い無音を挟む。無音をまたぐ発話の語に、
  # 提供元が無音の中や、無音の後の範囲の時刻を返すことがある。時刻の付け方は分かっていない（本番のジョブ408では「来日です。」の「です。」が68秒先の
  # 素材に入った）。無音の中で始まる語はその合図になるが、続く語の時刻もずれているので、移す語の数は時刻では決めず、
  # 前後の本文を読む全体補正に尋ねる。句読点や語句による判断もしない。
  module SeamWords
    module_function

    # 直前の素材との境目が不確かな素材。境目の無音の中で始まる語があるもの。
    #
    # @param segments [Array<AiAudioSegment>] 録音の素材（順）
    # @return [Set<Integer>] 後ろの素材の ID
    def uncertain(job, segments)
      starts = job.ai_audio_transcript_words.where(timing: "timed", time_basis: "provider").where.not(ai_audio_transcription_batch_id: nil)
        .pluck(:ai_audio_transcription_batch_id, :provider_start_ms).group_by(&:first).transform_values { |rows| rows.filter_map(&:last).sort }
      return Set.new if starts.empty?

      job.ai_audio_transcription_batches.where(id: starts.keys).pluck(:id, :results).each_with_object(Set.new) do |(id, results), found|
        Array(results&.fetch("timeline", nil)).each_cons(2) do |before, after|
          pause = before["sent_end_ms"]...after["sent_start_ms"]
          heard = starts.fetch(id).bsearch { |start| start >= pause.begin }
          next unless heard && pause.cover?(heard)

          left = segments.index { |segment| before["source_end_ms"] > segment.start_ms && before["source_end_ms"] <= segment.end_ms }
          right = segments.index { |segment| after["source_start_ms"] >= segment.start_ms && after["source_start_ms"] < segment.end_ms }
          # 1つの素材の中の無音では帰属は変わらない。間に語の無い素材を挟む所は、どの2つの境目か決まらない。
          found << segments[right].id if left && right == left + 1
        end
      end
    end

    # 答えに従って、隣り合う素材の間で語を移す。語の本文・順序・提供元の時刻は変えない。
    #
    # 移した語の時刻は、別の素材の音声の上にあったので信頼できない。正確な時刻は分からないまま、移した先の素材の中で、
    # 時刻の確かな隣の語との間にありうる範囲（bound）だけを持たせる。文章区間・再生・抽出はこの範囲を使う。
    #
    # @param edits [Hash{Integer => Hash}] 素材の ID から全体補正の結果。moved_words は Go が確かめた語数で、
    #   正なら素材の先頭から直前の素材へ、負なら直前の素材の末尾からこの素材へ移す
    # @param analyses [Hash{Integer => AiAudioAnalysis}] 素材の ID から解析。語を移した素材の本文を作り直す
    # @return [Integer] 移した語の数
    def move!(segments, edits, analyses)
      lists = Hash.new { |known, segment| known[segment] = TranscriptWords.display_words(segment).to_a }
      moved = segments.each_cons(2).sum do |left, right|
        count = edits.dig(right.id, "moved_words")
        next 0 unless count.is_a?(Integer) && !count.zero?

        before, after = lists[left], lists[right]
        # 本文は移した後のものになっているので、語だけを残すと食い違う。Go が同じ語で確かめた数なので起こらない。
        raise CollectionReview::InvalidOutput unless count.abs < (count.positive? ? after : before).size

        if count.positive?
          words = after.shift(count)
          place!(words, left, earlier: before.reverse.find { |word| word.timing == "timed" })
          before.concat(words)
        else
          words = before.pop(-count)
          place!(words, right, later: after.find { |word| word.timing == "timed" })
          after.unshift(*words)
        end
        count.abs
      end
      lists.each { |segment, words| analyses.fetch(segment.id).update!(transcription: TranscriptWords.text(words)) }
      moved
    end

    # 範囲は、隣の確かな語の内側ではなく外側の端までとる。隣の語の終わりは素材の終わりに切り詰められていることがあり、
    # 内側の端では長さが0になって、音声を抽出できない。
    def place!(words, segment, earlier: nil, later: nil)
      from = [ segment.start_ms, earlier&.bound_start_ms ].compact.max
      to = [ segment.end_ms, later&.bound_end_ms ].compact.min
      from, to = segment.start_ms, segment.end_ms unless from < to
      # outside: 提供元の時刻が、語のある素材の音声の上に無い。
      placed = { ai_audio_segment_id: segment.id, attribution: "bounds", timing: "outside", start_ms: nil, end_ms: nil, bound_start_ms: from, bound_end_ms: to }
      AiAudioTranscriptWord.where(id: words.map(&:id)).update_all(placed)
      words.each { |word| word.assign_attributes(placed) }
    end
  end
end
