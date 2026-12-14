module AiMaterials
  module BrowserTranscriptQuality
    SOUND_LABEL = /[\[(](?:music|noise|silence|applause|inaudible|音楽|雑音|無音|拍手|聞き取り不能)[\])]/i

    def self.invalid?(text)
      return false if text.blank?
      return true if text.count("\uFFFD") >= 2

      # 短い相槌は許容し、長い同文が連続する推論の暴走を検出する。
      normalized = text.unicode_normalize(:nfkc)
      return true if normalized.gsub(SOUND_LABEL, "").blank?

      characters = normalized.gsub(/[[:space:]]+/, "").chars
      seed_length = 16
      last_start = {}
      characters.each_cons(seed_length).with_index.any? do |seed, start|
        previous = last_start[seed]
        last_start[seed] = start
        next false unless previous

        period = start - previous
        length = period * seed_length.fdiv(period).ceil
        next false if previous + 3 * length > characters.length

        phrase = characters[previous, length]
        phrase == characters[previous + length, length] && phrase == characters[previous + 2 * length, length]
      end
    end
  end
end
