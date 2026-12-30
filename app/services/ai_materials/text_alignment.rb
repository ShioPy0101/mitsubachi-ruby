module AiMaterials
  # 補正の前後の本文を文字単位で対応づけ、元の本文の範囲に当たる部分を補正後の本文から取り出す。
  # 補正結果が区間（素材）単位の本文だけで残っているとき、文章区間ごとに見せるために使う。
  class TextAlignment
    # これより違いの多い本文は細かく対応づけず、違う部分全体を1つの置き換えとして扱う（計算量を抑える）。
    MAX_EDITS = 600

    def initialize(base, revised)
      @base = base.chars
      @revised = revised.chars
      @changes = changes
    end

    # 元の本文の from...to に当たる部分。隣り合う範囲を順に取り出すと、重複も欠落もなく補正後の本文になる。
    def slice(from, to)
      @revised[locate(from)...locate(to)].join
    end

    # 元の本文の位置（文字と文字の間）に当たる補正後の位置。前後の文字がどちらも両方の本文で対応するときだけ
    # 答える。slice と違い、違いに接する位置を前後のどちらかに寄せない。
    #
    # @return [Integer, nil] 違いに接していて決まらないときは nil
    def position_of(position)
      shift = 0
      @changes.each do |from, to, _revised_from, revised_to|
        break if position < from
        return if position <= to

        shift = revised_to - to
      end
      position + shift
    end

    private

    # 元の本文の位置に当たる補正後の位置。置き換えの途中と、文の終わりへの挿入（句読点など）は前の範囲に含める。
    def locate(position)
      return 0 if position <= 0
      return @revised.size if position >= @base.size

      shift = 0
      @changes.each do |from, to, revised_from, revised_to|
        return revised_from if position == from && to > from
        break if position < from
        return revised_to if position <= to

        shift = revised_to - to
      end
      position + shift
    end

    # 違う部分の [元の始まり, 終わり, 補正後の始まり, 終わり]。
    def changes
      shortest = [ @base.size, @revised.size ].min
      head = (0...shortest).find { |index| @base[index] != @revised[index] } || shortest
      tail = (0...shortest - head).find { |index| @base[-index - 1] != @revised[-index - 1] } || shortest - head
      left, right = @base[head...@base.size - tail], @revised[head...@revised.size - tail]
      return [] if left.empty? && right.empty?

      matched = matches(left, right) || []
      from = revised_from = 0
      (matched + [ [ left.size, right.size ] ]).each_with_object([]) do |(to, revised_to), found|
        found << [ head + from, head + to, head + revised_from, head + revised_to ] if to > from || revised_to > revised_from
        from, revised_from = to + 1, revised_to + 1
      end
    end

    # 両方に残る文字の位置の組（Myers の差分）。違いが MAX_EDITS を超えたら nil。
    def matches(left, right)
      reached = { 1 => 0 }
      history = []
      (0..[ left.size + right.size, MAX_EDITS ].min).each do |edits|
        history << reached.dup
        (-edits..edits).step(2) do |diagonal|
          down = diagonal == -edits || (diagonal != edits && reached[diagonal - 1] < reached[diagonal + 1])
          x = down ? reached[diagonal + 1] : reached[diagonal - 1] + 1
          y = x - diagonal
          while x < left.size && y < right.size && left[x] == right[y]
            x += 1
            y += 1
          end
          reached[diagonal] = x
          return trace(history, left.size, right.size) if x >= left.size && y >= right.size
        end
      end
      nil
    end

    def trace(history, x, y)
      pairs = []
      history.each_with_index.reverse_each do |reached, edits|
        diagonal = x - y
        down = diagonal == -edits || (diagonal != edits && reached[diagonal - 1] < reached[diagonal + 1])
        previous = down ? diagonal + 1 : diagonal - 1
        previous_x = edits.zero? ? 0 : reached[previous]
        previous_y = edits.zero? ? 0 : previous_x - previous
        while x > previous_x && y > previous_y
          x -= 1
          y -= 1
          pairs << [ x, y ]
        end
        x, y = previous_x, previous_y
      end
      pairs.reverse
    end
  end
end
