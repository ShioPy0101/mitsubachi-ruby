module AiMaterials
  # 保存先を内容で選ぶジョブ（folder_mode が existing）のための、Go・Gateway との受け渡し。
  #
  # 仕組みは AutoTagging と同じで、全体補正の入力に組織の既存フォルダを添え、意思決定モデルが選んだフォルダへファイルを移す。
  # タグと違うのは、1つのファイルの保存先が1つだけなことと、合うものが無いとき（ドライブ直下へ置く）も結果になること。
  # ここではフォルダを作らず、フォルダそのものの名前や場所も変えない。
  class AutoPlacement
    # Gateway が受け付ける数。ファイルの多いフォルダから渡す。
    MAX_OFFERED = 1_000
    MAX_DEPTH = 32

    # ポリシーで意思決定モデルを止めた組織のフォルダ名を、外部へ送らないよう、今の設定でも確かめる。
    def self.enabled?(job)
      job.places_by_content? && job.two_stage_collection? && ProcessingOptions.places_by_content?(ProcessingOptions.for(job.organization))
    end

    def initialize(job)
      @job = job
      @organization = job.organization
    end

    # @return [Hash] 入力の placement。whole は、録音が1つのファイルのままで、保存先も1つであることを表す
    def offered
      # 階層は上から辿る。途中のフォルダがゴミ箱にあるものや、上に辿れないものを候補にしないため。
      children = @organization.drive_items.active.directory.order(:id).pluck(:parent_id, :id, :name).group_by(&:first)
      folders = []
      level = children.fetch(nil, []).map { |_, id, name| [ id, [ name ] ] }
      MAX_DEPTH.times do
        folders.concat(level)
        level = level.flat_map { |parent_id, path| children.fetch(parent_id, []).map { |_, id, name| [ id, [ *path, name ] ] } }
      end
      counts = @organization.drive_items.active.file.group(:parent_id).count
      folders = folders.sort_by { |id, _| [ -counts.fetch(id, 0), id ] }.first(MAX_OFFERED)
      { whole: @job.naming_only?, folders: folders.map { |id, path| { id: id, path: path.map { |name| name.truncate(200) } } } }
    end

    # 選ばれたフォルダへファイルを移す。該当なしのファイルはドライブ直下へ移す。
    #
    # 答えの無いファイル（1回の要求に入りきらなかった、応答を使えなかった）は、新しく作った素材なら該当なしと同じに扱う。
    # 元からあるファイル（元音声）は、判断の無いまま動かさない。
    #
    # @param offered [Hash, nil] 保存されている入力の placement。渡していないフォルダの ID は使わない
    # @param selected [Array<Hash>, nil] 案の placements
    # @param items [Hash{Integer => DriveItem}] 素材の区間 ID から、そのファイル。結合した素材では、元の候補の ID がどれも同じファイルを指す
    # @return [Hash] 監査に残す件数
    def apply!(offered:, selected:, items:)
      return {} unless @job.places_by_content?

      answers = answers(offered, selected)
      choices = items.group_by { |_, item| item.id }.map do |_, pairs|
        [ pairs.first.last, @job.naming_only? ? answers[nil] : pairs.flat_map { |segment_id, _| answers[segment_id] } ]
      end
      # 振り分けられなくても、できあがった補正と命名の反映は止めない。
      { placement: ApplicationRecord.transaction(requires_new: true) { place!(choices) } }
    rescue ActiveRecord::ActiveRecordError => error
      Rails.logger.error("[ai_materials.auto_placement] failed audio_job_id=#{@job.id} error=#{error.class}: #{error.message}")
      { placement: { failed: true } }
    end

    private

    # 区間 ID（録音全体は nil）ごとの答え。値はフォルダの ID の配列で、該当なしは nil を1つ持つ。
    def answers(offered, selected)
      found = Hash.new { |_, _| [] }
      return found unless offered.is_a?(Hash) && self.class.enabled?(@job)

      ids = Array(offered["folders"]).filter_map { |folder| folder["id"] }.to_set
      # 候補が1つも無ければモデルには尋ねていないが、該当なしと分かっている。
      return Hash.new { |_, _| [ nil ] } if ids.empty?

      Array(selected).grep(Hash).each do |answer|
        id = answer["folder_id"]
        found[answer["item_id"]] += [ id ] if id.nil? || ids.include?(id)
      end
      found
    end

    def place!(choices)
      # 候補をまとめた素材では、答えのあるフォルダが1つに決まるときだけ使う。
      targets = choices.to_h { |item, answers| [ item, answers.compact.uniq.then { |ids| ids.first if ids.one? } ] }
      undecided = choices.filter_map { |item, answers| item if answers.empty? }
      kept = undecided.select { |item| item.id == @job.source_id }
      lock_plan = DriveItems::LockPlan.new(organization: @organization)
      lock_plan.lock_audio_placement!
      folders = @organization.drive_items.directory.where(id: targets.values.compact.uniq).to_a
      lock_plan.lock_items_by_id!([ *folders, *targets.keys ])
      # 選んだ後にゴミ箱へ移されたフォルダには入れない。ロックした後の状態で確かめる。
      usable = folders.select { |folder| folder.deleted_at.nil? && folder.purged_at.nil? }.map(&:id).to_set
      targets.each { |item, id| move!(item, usable.include?(id) ? id : nil) unless kept.include?(item) }
      placed = targets.count { |_, id| usable.include?(id) }
      { placed_count: placed, root_count: targets.size - placed - kept.size, undecided_count: undecided.size }
    end

    # 同じ名前のファイルがあれば、移す側に番号を付ける。元からあるファイルは変えない。
    def move!(item, parent_id)
      return if item.parent_id == parent_id

      name = DriveItems::NameConflict.new(organization: @organization, parent_id: parent_id, name: item.name, extension: item.extension,
        excluding_id: item.id).details.fetch(:suggested_name)
      item.update!(parent_id: parent_id, name: name)
    end
  end
end
