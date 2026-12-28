module AiMaterials
  # 一括処理で生成した素材の件数と一覧。
  #
  # 正本はジョブと素材を結ぶ ai_audio_segments。素材は後から改名・移動でき、保存先には以前からのファイルもあるため、
  # 保存先フォルダの中身やファイル名からは求めない。
  # 命名のみのジョブの区間は元ファイルの範囲を指し、新しいファイルを作らないので、素材に数えない。
  class SubmissionMaterials
    PAGE_SIZE = 50

    class << self
      # 履歴の一覧で submission ごとに問い合わせないよう、まとめて数える。
      #
      # @return [Hash{Integer => Integer}] submission の id ごとの、生成した素材の件数（0件なら含まない）
      def counts(submissions)
        generated.where(ai_audio_jobs: { ai_audio_submission_id: submissions.map(&:id) }).group("ai_audio_jobs.ai_audio_submission_id").count
      end

      # 読み込み済みの区間から数える。詳細の応答は進み具合のために区間をすべて読んでいる。
      def count_for(job)
        return 0 if job.naming_only?
        return job.ai_audio_segments.size unless job.materials_pending?

        job.ai_audio_segments.count { |segment| segment.drive_item_id != job.source_id }
      end

      def generated
        AiAudioSegment.materialized.where("(ai_audio_jobs.processing_options->>'naming_only') IS DISTINCT FROM 'true'")
      end
    end

    # @param job [AiAudioJob] 呼び出し元が、現在の組織と本人の submission に属することを確かめたジョブ
    def initialize(organization:, job:)
      @organization = organization
      @job = job
    end

    # 素材は作った順。続きは next_after を after に渡して読む。
    def page(after: 0)
      rows = self.class.generated.where(ai_audio_job_id: @job.id, position: (after + 1)..).order(:position).limit(PAGE_SIZE + 1).to_a
      segments = rows.first(PAGE_SIZE)
      # 別の組織へ移した素材の名前や所在を返さないよう、区間の drive_item を直接たどらず、組織の中から引き直す。
      items = @organization.drive_items.file.where(id: segments.map(&:drive_item_id)).index_by(&:id)
      {
        data: segments.map { |segment| material_json(segment, items[segment.drive_item_id]) },
        meta: { next_after: (segments.last.position if rows.size > PAGE_SIZE) }
      }
    end

    private

    # state: available（開ける。改名と組織内の移動を含む）、trashed（ゴミ箱。復元すると開ける）、deleted（完全削除）、
    # unavailable（この組織に無い。別の組織へ移した）。どの状態も drive_item の ID で判定し、名前や保存先は使わない。
    # 移動先の組織に閲覧者が所属していても、この組織の API からは移動先を知らせない。
    # 使えない素材も行は返す。黙って省くと、生成した件数と一覧が合わない理由が分からないため。
    def material_json(segment, item)
      state = material_state(item)
      # 完全削除した行にも名前は残っているが、消したファイルの情報なので返さない。
      item = nil if state == "deleted"
      { id: segment.id, drive_item_id: item&.id, name: item&.filename, position: segment.position,
        start_ms: segment.start_ms, end_ms: segment.end_ms, state: state }
    end

    def material_state(item)
      return "unavailable" unless item
      return "deleted" if item.purged_at

      item.deleted_at ? "trashed" : "available"
    end
  end
end
