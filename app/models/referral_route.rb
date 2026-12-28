# LP の「招待リンクをコピー」で作られた紹介リンクの経路。コピーされた順に { id, source, ts } を並べた配列。
#
# 識別子も時刻も未認証のブラウザが作り、書き換えも作り話もできる。誰がいつコピーしたかの証拠にはならないので、
# 認証・認可・監査や、招待リンクを使えるかの判定に使ってはならない。形式は LP と画面（mitsubachi-front）でもそろえる。
module ReferralRoute
  # LP は、この深さに達した経路には追加せず、そのままコピーする。
  MAXIMUM_DEPTH = 20
  ID = /\A[A-Za-z0-9_-]{16}\z/
  SOURCES = %w[lp_copy].freeze
  # 時計のずれた端末もあるので、今の時刻とは比べず、秒として扱える範囲（9999年まで）だけを確かめる。
  TIMESTAMPS = (1..253_402_300_799)

  module_function

  # @param value [Object] ブラウザから届いたままの値
  def valid?(value)
    return false unless value.is_a?(Array) && value.size.between?(1, MAXIMUM_DEPTH)

    # 同じ識別子を繰り返す経路は、コピーでは作られない。
    value.all? { |element| valid_element?(element) } && value.uniq { |element| element["id"] }.size == value.size
  end

  # 決めた項目のほかは受け付けない。端末の情報などを紛れ込ませて保存させないため。
  def valid_element?(element)
    return false unless element.is_a?(Hash) && element.keys.sort == %w[id source ts]

    id, source, timestamp = element.values_at("id", "source", "ts")
    id.is_a?(String) && ID.match?(id) && SOURCES.include?(source) && timestamp.is_a?(Integer) && TIMESTAMPS.cover?(timestamp)
  end
end
