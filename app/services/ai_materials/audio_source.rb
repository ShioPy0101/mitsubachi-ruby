module AiMaterials
  class AudioSource
    TYPES = {
      "mp3" => %w[audio/mpeg],
      "wav" => %w[audio/x-wav audio/wav],
      "flac" => %w[audio/flac audio/x-flac]
    }.freeze

    class Unsupported < StandardError; end
    class TooLarge < StandardError; end

    # 利用者が、送った後の音声を削除したか差し替えたか。システム起因の失敗と区別し、利用枠を返還しない。
    # 結果の保存を拒む条件にはファイルの欠損や権限の停止も含まれるので、利用者の操作だけをここで見分ける。
    def self.withdrawn?(organization, item_id, sha256)
      item = organization.drive_items.active.find_by(id: item_id)
      item.nil? || item.file_hash != sha256
    end

    # MP3 を強制する組織に保存できない音声か。拡張子と実データの種類のどちらかが音声なら対象にし、
    # 拡張子の偽装で通り抜けられないよう、両方が MP3 のときだけ許す。
    def self.mp3_required?(extension, content_type)
      extension = extension.to_s.downcase
      return false unless TYPES.key?(extension) || TYPES.values.flatten.include?(content_type)

      !(extension == "mp3" && TYPES.fetch("mp3").include?(content_type))
    end

    # 利用者が選んだ元音声。上限はシステム共通設定（ai_system_settings）の値。
    def self.source_path!(item)
      path!(item, Limits.max_source_bytes)
    end

    # 区間の音声を読むファイル。命名のみの区間は元ファイルの範囲なので、元音声の上限で確かめる。
    def self.segment_audio_path!(segment, item)
      segment.ai_audio_job.naming_only? ? source_path!(item) : segment_path!(item)
    end

    # 分割で作った区間ファイル。上限は内部の定数で、元音声の設定とは独立している。
    def self.segment_path!(item)
      path!(item, Limits::MAX_SEGMENT_FILE_BYTES)
    end

    def self.path!(item, max_bytes)
      raise Unsupported unless item.file? && DriveItem.valid_storage_key?(item.effective_storage_key)

      path = item.absolute_storage_path
      stat = path.lstat
      raise Unsupported unless stat.file? && stat.size.positive?
      raise TooLarge if stat.size > max_bytes
      raise Unsupported unless TYPES.fetch(item.extension.to_s.downcase, []).include?(Marcel::MimeType.for(path))

      path.to_s
    rescue SystemCallError
      raise ActiveRecord::RecordNotFound
    end
    private_class_method :path!
  end
end
