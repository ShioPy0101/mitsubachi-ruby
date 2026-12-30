module AiMaterials
  # 全体補正が1文ずつに分けた本文（sentences）を元の語列と照合し、語ごとの根拠（review_start）として残す。
  #   true  … その語から文が始まる
  #   false … その語は文の途中にある
  #   nil   … 照合できず決まらない。文の組み立て（TranscriptSentences）では句読点で判断する
  #
  # モデルの文字列は、語がどの文にあるかを調べるためだけに使い、本文にはしない。文を落としたり、重ねたり、
  # 入れ替えたりした答えでも、語とその順序・時刻は変わらず、照合できない所の根拠が付かないだけになる。
  module ReviewSentences
    # 句読点と空白は、モデルが補ったり省いたりするので照合に使わない。
    IGNORED = /[\p{P}\p{Z}\s]/

    module_function

    # @param sentences [Array<String>, nil] 素材の本文を1文ずつに分けたもの
    # @param starts_sentence [Boolean, nil] 素材の最初の文が新しい文か。false は直前の素材の文の続き
    def store!(analysis, sentences:, starts_sentence:)
      sentences = Array(sentences).grep(String)
      first = starts_sentence if [ true, false ].include?(starts_sentence)
      # 答えの無い素材では、前に得た根拠を消さない。
      return if sentences.empty? && first.nil?

      words = TranscriptWords.display_words(analysis.ai_audio_segment).pluck(:id, :text)
      return if words.empty?

      marks = starts(words.map(&:last), sentences)
      marks[0] = first
      words.map(&:first).zip(marks).group_by(&:last).each do |mark, rows|
        AiAudioTranscriptWord.where(id: rows.map(&:first)).update_all(review_start: mark)
      end
    end

    # 語ごとに、文の始まりか・文の途中か・決まらないかを求める。最初の語は、直前の素材との関係なので決めない。
    #
    # 本文の先頭からの照合と末尾からの照合が同じ位置を指すときだけ使う。同じ文の繰り返しをモデルが落とすと、
    # どの回が落ちたかは決まらず、片方からの照合だけでは決まったように見えるため。
    #
    # @return [Array<Boolean, nil>]
    def starts(texts, sentences)
      texts = texts.map { |text| text.gsub(IGNORED, "") }
      sentences = sentences.map { |sentence| sentence.gsub(IGNORED, "") }.reject(&:empty?)
      base, revised = texts.join, sentences.join
      return Array.new(texts.size) if revised.empty?

      edges = sentences.each_with_object([ 0 ]) { |sentence, found| found << found.last + sentence.length }.to_set
      forward = TextAlignment.new(base, revised)
      backward = TextAlignment.new(base.reverse, revised.reverse)
      offset = 0
      texts.map do |text|
        start = offset
        offset += text.length
        next if start.zero? || text.empty?

        position = forward.position_of(start)
        next unless position && backward.position_of(base.length - start) == revised.length - position

        edges.include?(position)
      end
    end
  end
end
