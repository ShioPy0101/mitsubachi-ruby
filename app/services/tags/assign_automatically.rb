module Tags
  # 自動処理が選んだタグをファイルに付ける。既存のタグは ID で、まだ無いタグは名前で受け取る。
  #
  # 付けるだけで、外すことはしない。すでにある付与の行（手動の付与、利用者が外した記録を含む）には触れないので、
  # 手動のタグを自動に変えたり、利用者が外したタグを付け直したりしない。
  class AssignAutomatically
    Selection = Data.define(:drive_item_id, :tag_id, :name)

    def initialize(organization:)
      @organization = organization
    end

    # 呼び出し側のトランザクションの中で使う。組織のファイル・タグでないものは、理由を返さずに除く。
    #
    # @param selections [Array<Selection>] tag_id が nil のものは name で組織のタグを探し、無ければ作る
    # @return [Integer] 新しく付けた数
    def call(selections)
      items = @organization.drive_items.active.file.where(id: selections.map(&:drive_item_id)).order(:id).lock("FOR SHARE").pluck(:id).to_set
      selections = selections.select { |selection| items.include?(selection.drive_item_id) }
      named = Catalog.new(organization: @organization).resolve!(selections.select { |selection| selection.tag_id.nil? }.map(&:name))

      pairs = selections.filter_map do |selection|
        tag_id = selection.tag_id || named[selection.name]&.id
        [ selection.drive_item_id, tag_id ] if tag_id
      end.uniq
      # 選んだ後に管理者が削除したタグは付けない。確かめてから付けるまで、削除も待たせる。
      usable = @organization.tags.active.where(id: pairs.map(&:last)).order(:id).lock("FOR SHARE").pluck(:id).to_set
      rows = pairs.select { |_, tag_id| usable.include?(tag_id) }
        .map { |item_id, tag_id| { drive_item_id: item_id, tag_id: tag_id, source: "automatic" } }
      rows.empty? ? 0 : @organization.drive_item_tags.insert_all(rows, unique_by: :idx_drive_item_tags_pair, returning: :id).length
    end
  end
end
