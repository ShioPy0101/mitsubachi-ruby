module DriveItems
  class LockPlan
    def initialize(organization:)
      @organization = organization
    end

    # AI jobs can allocate names in a root directory (which has no parent row
    # to lock). Serialize their name allocation within the organization.
    def lock_audio_placement!
      key = ApplicationRecord.connection.quote("audio-placement:#{@organization.id}")
      ApplicationRecord.connection.execute("SELECT pg_advisory_xact_lock(hashtextextended(#{key}, 0))")
    end

    def lock_active_parent!(parent_id)
      return nil if parent_id.blank?

      parent = @organization.drive_items.active.directory.find(parent_id)
      lock_items_by_id!([ parent ])

      # active tree invariant は lock 後に再確認する。事前 SELECT と child save の間に
      # parent が trash/purge へ進んだ場合、この地点で作成を止める。
      raise ActiveRecord::RecordNotFound if parent.deleted_at.present? || parent.purged_at.present?

      parent
    end

    def lock_active_parent_with_items!(parent_id, items)
      parent = parent_id.present? ? @organization.drive_items.find(parent_id) : nil
      locked = lock_items_by_id!([ parent, *Array(items) ])
      return locked if parent.nil?

      # replace/restore 等で親と対象 item を同時に扱う場合も、DriveItem は意味役割ではなく
      # id 昇順で lock する。lock 後に parent の active directory 条件を再確認する。
      parent.reload
      raise ActiveRecord::RecordNotFound if parent.deleted_at.present? || parent.purged_at.present?
      raise ActiveRecord::RecordNotFound unless parent.directory?

      locked
    end

    def lock_items_by_id!(items)
      Array(items).compact.uniq(&:id).sort_by(&:id).each(&:lock!)
    end

    def lock_tree_stably!(root)
      locked_ids = {}

      loop do
        items = DriveItems::TreeCollector.new(root: root).call
        new_items = items.reject { |item| locked_ids.key?(item.id) }
        lock_items_by_id!(new_items)
        new_items.each { |item| locked_ids[item.id] = true }

        # directory を trash する request が parent lock を待っている間に、upload 側は
        # その parent 配下へ child を commit し得る。parent lock 取得後に再収集し、
        # 新しく見えた子孫も lock するまで繰り返すことで、deleted parent 配下に
        # active child が残る状態を防ぐ。
        latest_items = DriveItems::TreeCollector.new(root: root).call
        return latest_items if latest_items.all? { |item| locked_ids.key?(item.id) }
      end
    end
  end
end
