module AiMaterials
  # 無音で切った素材の境界が、1つの発話の途中かどうかを文字起こしから判定する。DB もモデルも使わない。
  #
  # 規則で決まる境界はここで merge / keep に決め、過剰分割の疑いがあって決めきれないものだけを ask にする。
  # 句読点・時刻はどちらも誤ることがあるので、1つの根拠だけで結合しない。根拠が弱ければ、結合ではなく ask か keep にする。
  # 話題・駅名・話者が同じことは、結合の根拠に使わない（話者の情報は文字起こしに無い）。
  module MaterialBoundaries
    # 前後の素材。text は素材の文字起こし、transcribed は文字起こしを得たか。
    Side = Struct.new(:start_ms, :end_ms, :text, :transcribed, keyword_init: true)

    # これより長い間を挟むものは、文の途中とみなさない。鉄道放送の文中の間は長いことがあるので、余裕を取る。
    MAX_SILENCE_MS = 15_000
    # 規則だけで結合してよい間の長さ。これより長ければ、文がつながって見えてもモデルに確かめる。
    RULE_MERGE_SILENCE_MS = 3_000
    # 結合した素材の最大の長さ。素材の長さの上限として既にある値（Limits::BROWSER_SEGMENT_MS）に合わせる。
    MAX_MERGED_MS = Limits::BROWSER_SEGMENT_MS

    CLOSERS = /[\s。．.！？!?、，,…・」』）)”’"']+\z/
    # 文として言い切っている終わり方。句読点が抜けていても文の終わりとみなす。
    COMPLETE = /(?:です|ます|でした|ました|ません|ませ|ましょう|でしょう|ください|下さい)(?:か|ね|よ)?\z/
    # 後ろに続きが要る終わり方。体言や言い切りの後には来ない助詞だけに絞る。
    DEPENDENT = /[はをにへが]\z/
    # 続きが要ることも、語の一部のこともある終わり方。
    LOOSE = /(?:の|と|で|や|も|から|まで|より|て|って|および|及び|ので|けれど|けど|ため|方面)\z/
    # 助詞の「は」で終わらない挨拶。
    GREETING = /(?:こんにちは|こんばんは)\z/
    # 前の文が無いと始まらない語。
    CONTINUATION = /\A[、，,\s]*(?:です|でした|ます|ました|ません|ください|下さい|ので|けれど|けど|のため|により|による|行き|方面|を|は、|が、|に、|へ、|と、|で、)/
    # 放送の始まりによくある言葉。前が途切れて見えても、別の放送が始まったのかもしれない。
    OPENER = /\A(?:まもなく|間もなく|次は|つぎは|お待たせ|お知らせ|ご案内|ご乗車|本日|毎度|ただいま|只今|この電車|この列車|当駅|駆け込み|[0-9０-９一二三四五六七八九十]+番)/
    JAPANESE = /\A[\p{Han}\p{Hiragana}\p{Katakana}0-9０-９]/
    NOUN_END = /[\p{Han}\p{Katakana}ー々0-9０-９]\z/

    module_function

    # @param silence_ms [Integer] 元音声の間（圧縮した音声の間ではない）
    # @param uncertain_times [Boolean] 境界の付近の語の時刻が信用できず、語が反対側に入っているかもしれない
    # @param missing [Boolean] 境界の付近の文字起こしが欠けている
    # @return [Array(String, String)] merge・keep・ask と、その理由
    def judge(left, right, silence_ms:, uncertain_times: false, missing: false)
      return keep("transcription_unavailable") unless left.transcribed && right.transcribed
      return keep("transcript_missing") if missing
      return keep("no_speech") if left.text.blank? || right.text.blank?
      return keep("long_silence") if silence_ms > MAX_SILENCE_MS
      return keep("over_limit") if right.end_ms - left.start_ms > MAX_MERGED_MS

      stem = left.text.sub(CLOSERS, "")
      following = right.text.strip
      ended = TranscriptSentences.sentence_end?(left.text, following)
      return ask("continuation_head") if following.match?(CONTINUATION)
      return keep("sentence_complete") if stem.match?(COMPLETE)

      dependent = stem.match?(DEPENDENT) && !stem.match?(GREETING)
      if ended
        # 言い切っていないのに句点があるもの。句点が誤りかもしれない。
        return ask("punctuation_doubtful") if dependent || stem.match?(LOOSE)
        return ask("noun_end") if stem.match?(NOUN_END) && !left.text.match?(/[！？!?]#{CLOSERS.source}|[！？!?]\z/)

        return keep("sentence_end")
      end
      return ask("no_sentence_end") unless dependent
      return ask("dependent_tail_uncertain") if uncertain_times || silence_ms > RULE_MERGE_SILENCE_MS || following.match?(OPENER) || !following.match?(JAPANESE)

      [ "merge", "dependent_tail" ]
    end

    # 結合する境界から、最終的な区間の組を作る。3つ以上に切れた文は1つにまとまる。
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

    def keep(reason) = [ "keep", reason ]

    def ask(reason) = [ "ask", reason ]
  end
end
