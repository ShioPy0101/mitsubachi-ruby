module AiMaterials
  # 自動タグ付与のための、Go・Gateway との受け渡し。
  #
  # 全体補正の入力に組織の既存タグを添え、意思決定モデルが選んだタグを、判定した素材のファイルに付ける。
  # 駅名の補正が要らない録音では、タグだけが選ばれて返る（どちらを尋ねるかは Gateway が決める）。
  # 新しいタグの候補は Gateway が作り、ここでは名前としてだけ扱う（何の名前かは解釈しない）。
  class AutoTagging
    # Gateway が受け付ける数。よく使われているタグから渡す。
    MAX_OFFERED = 200

    # ジョブを作ったときと今の両方で有効なときだけ行う。途中で無効にした組織のタグ名を、外部へ送らないため。
    def self.enabled?(job)
      job.two_stage_collection? && job.processing_options["auto_tagging"] == true &&
        ProcessingOptions.for(job.organization)["auto_tagging"] == true
    end

    def initialize(job)
      @job = job
      @organization = job.organization
    end

    # @return [Array<Hash>] 入力の tags。改名したタグには元の名前を添え、同じものが新しい候補にならないようにする
    def offered
      counts = @organization.drive_item_tags.visible.group(:tag_id).count
      tags = @organization.tags.active.to_a.sort_by { |tag| [ -counts.fetch(tag.id, 0), tag.id ] }.first(MAX_OFFERED)
      tags.map do |tag|
        { id: tag.id, name: tag.name, aliases: [ tag.origin_name ].compact.without(tag.normalized_name) }
      end
    end

    # 選ばれたタグを付ける。素材ごとに選ばれているので、録音全体のタグをすべての素材に広げることはない。
    # 命名のみの録音では、どの素材も元ファイルを指すので、元ファイルに集まる。
    #
    # @param offered [Array<Hash>, nil] 保存されている入力の tags。渡していないタグの ID は使わない
    # @param selected [Array<Hash>, nil] 案の tags。nil はモデルに尋ねていない
    # @param items [Hash{Integer => DriveItem}] 素材の区間 ID から、そのファイル
    # @return [Hash] 監査に残す件数。尋ねていなければ空
    def apply!(offered:, selected:, items:)
      return {} unless offered.is_a?(Array) && selected.is_a?(Array) && self.class.enabled?(@job)

      ids = offered.filter_map { |tag| tag["id"] }.to_set
      selections = selected.filter_map { |tag| selection(tag, ids, items) }
      # タグは補助の情報なので、付けられなくても、できあがった補正と命名の反映は止めない。
      attached = DriveItemTag.transaction(requires_new: true) { Tags::AssignAutomatically.new(organization: @organization).call(selections) }
      { tagged_count: attached, rejected_tag_count: selected.size - selections.size }
    rescue ActiveRecord::ActiveRecordError => error
      Rails.logger.error("[ai_materials.auto_tagging] failed audio_job_id=#{@job.id} error=#{error.class}: #{error.message}")
      { tagging_failed: true }
    end

    private

    def selection(tag, offered_ids, items)
      return unless tag.is_a?(Hash) && (item = items[tag["item_id"]])

      id, name = tag.values_at("tag_id", "name")
      return unless id.nil? ? name.is_a?(String) : offered_ids.include?(id)

      Tags::AssignAutomatically::Selection.new(item.id, id, name)
    end
  end
end
