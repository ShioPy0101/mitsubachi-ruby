module AiMaterials
  class SegmentFilename
    # A proposed title is cleaned, not refused: characters a name cannot hold
    # become spaces and it is cut to a length a file name holds. Whatever its
    # length or script, a title with something left is used.
    def self.clean(title)
      return unless title.is_a?(String)

      stem = title.scrub("").unicode_normalize(:nfkc).gsub(/[<>:"\/\\|?*\p{Cc}\p{Cf}]/, " ")
        .strip.sub(/(?:\.mp3)+\z/i, "").gsub(/\s+/, " ").gsub(/\A[. ]+|[. ]+\z/, "")
      stem = stem.each_grapheme_cluster.take(60).join.rstrip
      stem.presence
    end

    def self.apply(item, segment, title)
      # 呼び出し元が DriveItem の行ロックを取得する。作成時の仮名と更新時刻を
      # 両方確認し、手動で一度変更して仮名に戻した素材も保護する。
      return false if segment.ai_audio_job.processing_options&.key?("folder_mode")

      return false unless title && item.extension == "mp3" &&
          item.parent_id.present? && item.parent_id == segment.ai_audio_job.output_folder_id &&
          item.name == AiAudioSegment.provisional_name(segment.position) && item.updated_at == item.created_at

      prefix = format("%03d_%s", segment.position, title)
      siblings = segment.ai_audio_job.organization.drive_items.active.where(parent_id: item.parent_id, extension: item.extension)
      1.upto(20) do |attempt|
        name = attempt == 1 ? prefix : "#{prefix} (#{attempt})"
        next if siblings.exists?(name: name)

        begin
          # 名前を並行登録された場合も、savepoint 内で一意制約を処理し、解析結果は保存できるようにする。
          ApplicationRecord.transaction(requires_new: true) { item.update!(name: name) }
          return true
        rescue ActiveRecord::RecordNotUnique
          item.reload
        end
      end
      false
    end
  end
end
