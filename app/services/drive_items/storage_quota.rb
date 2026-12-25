module DriveItems
  # テナントの保存容量。上限は AI利用ポリシーの storage_limit_bytes で、AI の利用許可や利用量制限の有効・無効とは独立に効く。
  #
  # 使用量は、管理画面がこれまで表示してきた値と同じ「完全削除していないファイルの合計」。ゴミ箱のファイルは
  # 実体が残るので含め、完全削除で減る。そのため復元では増えず、確認も要らない。
  # アップロード中の一時ファイル・サムネイル・AI の中間ファイルは DriveItem ではないので含めない。
  #
  # 上限を下げて使用量が超えても既存のファイルは消さない。増やす操作だけを拒み、閲覧・削除・同じ組織内の移動は許す。
  class StorageQuota
    # 組織ごとの advisory lock の1つ目の鍵。
    LOCK_NAMESPACE = 1_734_026_883
    CODE = :storage_limit_exceeded
    MESSAGE = "テナントの保存容量の上限を超えるため保存できません。不要なファイルを完全に削除するか、システム管理者に連絡してください"

    class Exceeded < StandardError
      attr_reader :details

      def initialize(details)
        super(MESSAGE)
        @details = details
      end
    end

    def initialize(organization)
      @organization = organization
    end

    # 画面に出す値。trash は used の内数で、通常のファイルは used - trash。ゴミ箱への移動と復元では内訳だけが変わる。
    def usage
      used, trash = files.pick(Arel.sql("COALESCE(SUM(file_size), 0)"), Arel.sql("COALESCE(SUM(file_size) FILTER (WHERE deleted_at IS NOT NULL), 0)"))
      { storage_limit_bytes: limit_bytes, storage_used_bytes: used.to_i, storage_trash_bytes: trash.to_i }
    end

    def used_bytes
      files.sum(:file_size)
    end

    # 保存前の早い段階の確認。ロックしないので、確定するときに reserve! でもう一度確かめる。
    def check!(bytes)
      limit = limit_bytes
      return unless limit

      used = used_bytes
      raise Exceeded, { limit_bytes: limit, used_bytes: used, requested_bytes: bytes } if limit.zero? || used + bytes > limit
    end

    # ファイルの行を作るトランザクションの中で、その直前に呼ぶ。別々のフォルダへの同時の保存は親のロックでは
    # 直列にならないので、組織の鍵で合計から作成までを1つずつにする。上限の無い組織は待たせない。
    # 親や素材の行のロックを取った後に呼ぶこと（先に取ると、行のロックを待つ保存と互いに待ち合う）。
    def reserve!(bytes)
      return unless limit_bytes

      connection = ApplicationRecord.connection
      connection.execute(ApplicationRecord.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?, ?)", LOCK_NAMESPACE, @organization.id % (2**31) ]))
      check!(bytes)
    end

    private

    def files
      @organization.drive_items.not_purged.file
    end

    # ポリシーの変更を次の保存から効かせるため、読み込み済みの関連を使わない。
    def limit_bytes
      AiUsagePolicy.where(id: @organization.ai_usage_policy_id).pick(:storage_limit_bytes)
    end
  end
end
