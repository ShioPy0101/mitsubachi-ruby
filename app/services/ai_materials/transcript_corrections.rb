module AiMaterials
  # 補正（全体補正・素材ごとの補正）を語に重ねる。語の文と時刻はそのまま残し、置き換えが及ぶ語を
  # まとまり（group_leader_id）にして、先頭の語に補正後の文を置く。語を途中で切って時刻を作ることはしない。
  # 全体補正が示した文の始まり（breaks）は、語ごとの根拠（review_start）として残し、文の組み立てに使う。
  module TranscriptCorrections
    module_function

    # corrected: 素材の文（analysis.transcription）を補正した文。changes: 置き換えの組（before/after）。
    # breaks: 文の始まりになる単位の番号（1始まり）。単位は display_words の語。1 は素材の最初の語が
    # 前の素材の続きでなく文の始まりであること。
    def correct!(analysis, corrected, changes: nil, breaks: nil)
      words = TranscriptWords.display_words(analysis.ai_audio_segment).to_a
      return if words.empty?

      base = analysis.transcription.to_s
      starts = sentence_starts(breaks, words.size)
      corrected = base if !(corrected.is_a?(String) && corrected.present?) && starts
      return unless corrected.is_a?(String) && corrected.present?

      offsets = text_offsets(base, words)
      return unless offsets
      edits = replacement_offsets(base, corrected, changes)
      return unless edits

      groups = words.each_index.map { |index| [ index, index ] }
      edits.each do |start, finish, _text|
        first = offsets.index { |_left, right| right > start } || offsets.size - 1
        last = offsets.rindex { |left, _right| left < finish } || first
        related = groups.select { |left, right| left <= [ first, last ].max && right >= first }
        next if related.empty?
        groups -= related
        groups << [ related.map(&:first).min, related.map(&:last).max ]
      end
      ids = words.map(&:id)
      AiAudioTranscriptWord.where(id: ids).update_all(group_leader_id: nil, corrected_text: nil)
      groups = groups.sort
      plain = groups.filter_map { |first, last| first if first == last && edits.none? { |start, finish, _| start < offsets[first].last && finish > offsets[first].first } }.to_set
      groups.each do |first, last|
        next if plain.include?(first)

        left, right = offsets[first].first, offsets[last].last
        text = base[left...right].dup
        edits.reverse_each do |start, finish, replacement|
          next unless start >= left && finish <= right && (start < right || last == words.size - 1)
          text[start - left...finish - left] = replacement
        end
        AiAudioTranscriptWord.where(id: ids[first..last]).update_all(group_leader_id: ids[first])
        AiAudioTranscriptWord.where(id: ids[first]).update_all(corrected_text: spaced(text.strip, base, left, right,
          before: (words[first - 1].text if plain.include?(first - 1)), after: (words[last + 1].text if plain.include?(last + 1))))
      end
      # 補正が見た語にだけ根拠を残す。素材の最初の語は、文の始まりと答えたときだけ根拠にする（答えないことは
      # 前の素材の続きという根拠にしない）。
      return unless starts

      AiAudioTranscriptWord.where(id: ids.drop(1)).update_all(review_start: false)
      AiAudioTranscriptWord.where(id: starts.map { |index| ids[index] }).update_all(review_start: true)
    end

    # 補正後の文に、本文で前後の語との間にあった空白を付ける。語をつなぐとき（TranscriptWords.join）は英数字どうしの
    # 間にしか空白を入れないので、補正後が英数字でなくなると、ここで残さない限り空白が失われる。
    # 前後の語がその空白を自分で持つときは、二重に付けない。
    # before・after: 前後の補正しない語の文。まとまりや端なら nil（まとまりどうしの空白は、後ろのまとまりが前に付ける）。
    def spaced(text, base, left, right, before:, after:)
      return text if text.empty?

      lead = before&.match?(/\s\z/) ? "" : base[...left][/\s*\z/]
      trail = after.nil? || after.match?(/\A\s/) ? "" : base[left...right][/\s*\z/]
      "#{lead}#{text}#{trail}"
    end

    # 文の始まりになる語の位置（0始まり）。不正な値なら nil（根拠として使わない）。
    def sentence_starts(breaks, size)
      return unless breaks.is_a?(Array) && breaks.any?
      return unless breaks.all? { |unit| unit.is_a?(Integer) && unit.between?(1, size) }

      breaks.uniq.sort.map { |unit| unit - 1 }
    end

    def text_offsets(base, words)
      starts = []
      cursor = 0
      words.each do |word|
        text = word.text.strip
        if text.empty?
          starts << cursor
          next
        end
        found = base.index(text, cursor)
        return unless found && base[cursor...found].strip.empty?
        starts << found
        cursor = found + text.length
      end
      return unless base[cursor..].strip.empty?
      starts[0] = 0
      starts.each_with_index.map { |start, index| [ start, starts[index + 1] || base.length ] }
    end

    def replacement_offsets(base, corrected, changes)
      return [] if base == corrected
      if changes.is_a?(Array) && changes.any?
        result = +""
        cursor = 0
        edits = []
        changes.each do |change|
          break unless change.is_a?(Hash)
          before, after = change.values_at("before", "after")
          break unless before.is_a?(String) && before.present? && after.is_a?(String)
          found = base.index(before, cursor)
          break unless found && !base.index(before, found + before.length)
          result << base[cursor...found] << after
          cursor = found + before.length
          edits << [ found, cursor, after ]
        end
        return edits if edits.size == changes.size && result + base[cursor..] == corrected
      end
      # A provider that returns corrected text without offsets may change a
      # whole phrase. Keep its entire affected raw interval together.
      left = 0
      max = [ base.length, corrected.length ].min
      left += 1 while left < max && base[left] == corrected[left]
      suffix = 0
      suffix += 1 while suffix < max - left && base[-suffix - 1] == corrected[-suffix - 1]
      [ [ left, base.length - suffix, corrected[left...corrected.length - suffix] ] ]
    end
  end
end
