module Tags
  # 利用者による、1つ以上のファイルへの既存タグの付与・解除。
  #
  # 権限はファイルの操作と同じで、組織の有効なメンバーなら誰でも行える。組織の確認は呼び出し側が済ませ、
  # ここではファイルとタグの両方をその組織の関連から引く。1つでも使えない ID があれば、全体を変えない。
  class UpdateAssignments
    MAX_ITEMS = 500
    MAX_TAGS = 50

    Result = Data.define(:status, :message, :item_count) do
      def success? = status == :ok
    end

    def initialize(organization:, user:, drive_item_ids:, add_tag_ids:, remove_tag_ids:)
      @organization = organization
      @user = user
      @item_ids, @add_ids, @remove_ids = [ drive_item_ids, add_tag_ids, remove_tag_ids ].map { |ids| normalize(ids) }
    end

    # @return [Result]
    def call
      return failure(:unprocessable_content, "ファイルとタグを指定してください") unless valid_request?

      DriveItemTag.transaction do
        # 確かめてから付けるまでの間に、ゴミ箱への移動・完全削除・タグの削除が割り込まないように行を保持する。
        # 順序は自動付与と同じく、ファイル、タグの順。
        items = @organization.drive_items.active.file.where(id: @item_ids).order(:id).lock("FOR SHARE").pluck(:id)
        next failure(:not_found, "指定されたファイルが見つかりません") unless items.size == @item_ids.size

        tag_ids = @add_ids | @remove_ids
        tags = @organization.tags.active.where(id: tag_ids).order(:id).lock("FOR SHARE").pluck(:id)
        next failure(:not_found, "指定されたタグが見つかりません") unless tags.size == tag_ids.size

        attach!
        detach!
        Result.new(:ok, "タグを更新しました", items.size)
      end
    end

    private

    def attach!
      return if @add_ids.empty?

      rows = @item_ids.product(@add_ids).map do |item_id, tag_id|
        { drive_item_id: item_id, tag_id: tag_id, source: "manual",
          created_by_user_id: @user.id, removed_at: nil }
      end
      # 自動で付いたタグや以前に外したタグも、利用者が選んだ付与に置き換える。以後の自動処理では外れない。
      @organization.drive_item_tags.upsert_all(rows, unique_by: :idx_drive_item_tags_pair, update_only: %i[source created_by_user_id removed_at])
    end

    def detach!
      return if @remove_ids.empty?

      @organization.drive_item_tags.visible.where(drive_item_id: @item_ids, tag_id: @remove_ids)
        .update_all(removed_at: Time.current, updated_at: Time.current)
    end

    def valid_request?
      @item_ids&.any? && @add_ids && @remove_ids && (@add_ids | @remove_ids).any? && (@add_ids & @remove_ids).empty? &&
        @item_ids.size <= MAX_ITEMS && (@add_ids | @remove_ids).size <= MAX_TAGS
    end

    # 整数の配列でなければ nil。文字列を 0 などに読み替えて、別の対象を変えないため。
    def normalize(ids)
      return [] if ids.nil?

      ids.uniq if ids.is_a?(Array) && ids.all? { |id| id.is_a?(Integer) && id.between?(1, 2**63 - 1) }
    end

    def failure(status, message)
      Result.new(status, message, 0)
    end
  end
end
