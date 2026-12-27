module AiMaterials
  module Tracing
    # 同じ文の繰り返しを数える。モデルが同じ文を出し続けた応答を、SQL を書かずに見つけるための計測で、
    # 繰り返しの原因や、提供元がなぜ止まったかを示すものではない。
    module RepeatedText
      SENTENCE = /[^。．！？!?\n]*[。．！？!?\n]+|[^。．！？!?\n]+\z/
      SHOWN = 5
      MAX_SHOWN_CHARS = 300

      module_function

      # @return [Hash, nil] 文が無ければ nil。repeated は、全文に占める文字数の多い順の、2回以上現れた文
      def summary(text)
        return if text.blank?

        # 前後の空白だけが違う文は同じ文として数える。割合は、空白も含めた元の文字数で求める。
        occurrences = Hash.new { |hash, key| hash[key] = [ 0, 0 ] }
        text.scan(SENTENCE) do |sentence|
          key = sentence.strip
          next if key.empty?

          occurrences[key][0] += 1
          occurrences[key][1] += sentence.length
        end
        repeated = occurrences.select { |_key, (count, _chars)| count > 1 }.sort_by { |_key, (_count, chars)| -chars }
        { characters: text.length, sentence_count: occurrences.values.sum(&:first), distinct_sentence_count: occurrences.size,
          repeated: repeated.first(SHOWN).map { |key, (count, chars)|
            { text: key.truncate(MAX_SHOWN_CHARS), count: count, characters: chars, share_percent: (chars * 100.0 / text.length).round(2) }
          } }
      end
    end
  end
end
