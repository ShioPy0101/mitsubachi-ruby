module AiMaterials
  # 組織が希望する素材名の形式や具体例。全体補正の入力に添え、文章補正・命名のモデルだけが参考にする。
  #
  # 名前の形式としては解釈しない。どう書いてもよく、形式を満たせない素材の名前も通常の名前として扱う。
  module NamingExamples
    class Invalid < StandardError; end

    # Gateway が受け付ける数に合わせる。長さの単位は文字。
    MAX_COUNT = 20
    MAX_LENGTH = 50

    module_function

    # @param input [Object] 利用者の入力
    # @return [Array<String>] 保存する値。空の行と重複は除く
    # @raise [Invalid] 文字列の配列でない、長すぎる、多すぎる
    def normalize(input)
      raise Invalid unless input.is_a?(Array) && input.all? { |value| value.is_a?(String) && value.valid_encoding? }

      examples = input.map { |value| value.gsub(/[[:cntrl:]]+/, " ").gsub(/\A[[:space:]]+|[[:space:]]+\z/, "") }.reject(&:empty?).uniq
      raise Invalid if examples.size > MAX_COUNT || examples.any? { |value| value.length > MAX_LENGTH }

      examples
    end

    # 名前を変えないジョブと、題名を1回の要求で決めない従来のジョブには渡さない。
    #
    # @return [Hash] 全体補正の入力に加える項目。設定が無ければ空で、これまでの入力と変わらない
    def for_input(job)
      examples = job.organization.naming_examples
      return {} if examples.empty? || job.keep_names? || !job.two_stage_collection?

      # 命名のみでは、録音全体に提案された名前（folder_title）が、保存する音声の名前になる。
      { naming_examples: examples, **(job.naming_only? ? { names_recording: true } : {}) }
    end
  end
end
