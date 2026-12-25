module Tags
  # 候補の名前を組織のタグに結び付け、無ければ作る。人が作る API は無く、呼ぶのは自動処理だけ。
  #
  # 利用者の判断を名前の一致より優先する。
  #   改名したタグ: 作られたときの名前（origin_name）の候補も、いまのタグに結び付ける。
  #   削除したタグ: 同じ名前の候補からは作り直さず、結果に含めない。
  class Catalog
    def initialize(organization:)
      @organization = organization
    end

    # @param names [Array<String>] 候補の名前。タグ名に使えないものは結果に含めない
    # @return [Hash{String => Tag}] 候補の名前から、付与してよいタグへの対応
    def resolve!(names)
      # 名前の順に作り、同じ候補を別の順で持つ処理どうしが互いを待ち合わないようにする。
      names.uniq.sort.filter_map { |name| (tag = resolve_one!(name)) && [ name, tag ] }.to_h
    end

    private

    def resolve_one!(name)
      candidate = Tag.new(organization: @organization, name: name)
      return unless candidate.valid?

      known(candidate.normalized_name) { |tag| return tag }
      # 並行する処理が先に作ったときは一意制約で何も入らない。どちらの処理も、残った1行を読み直して使う。
      now = Time.current
      @organization.tags.insert_all([ { name: candidate.name, normalized_name: candidate.normalized_name,
        origin_name: candidate.normalized_name, created_at: now, updated_at: now } ], record_timestamps: false)
      known(candidate.normalized_name) { |tag| return tag }
    end

    # 見つかったタグ（削除済みなら nil）を渡す。何も無ければ呼ばない。
    def known(normalized_name)
      active = @organization.tags.active.find_by(normalized_name: normalized_name)
      return yield(active) if active

      earlier = @organization.tags.find_by(origin_name: normalized_name) ||
        @organization.tags.find_by(normalized_name: normalized_name)
      yield(earlier.deleted_at ? nil : earlier) if earlier
    end
  end
end
