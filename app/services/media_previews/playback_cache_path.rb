module MediaPreviews
  # MP3 の再生専用ファイル（MP4 コンテナ）の cache path。
  #
  # thumbnail と同じ item directory に置き、purge 時の一括削除をそのまま使う。
  class PlaybackCachePath < CachePath
    VERSION = "playback-v1"

    def relative_path
      item_relative_root.join(VERSION, "#{source_version}.mp4")
    end

    # 変換できなかった Original を Range request のたびに再変換しないための印。
    def failure_path
      verified_path(absolute_path.dirname.join(".#{absolute_path.basename}.failed"))
    end

    def etag
      Digest::SHA256.hexdigest([ drive_item.id, source_version, VERSION ].join(":"))
    end

    private

    # 改名やタグの変更でも updated_at は変わる。大きな音声を作り直さないよう、内容だけから version を決める。
    # hash のない古い item は、保存のたびに新しくなる storage_key で内容を区別する。
    def source_version
      source = drive_item.file_hash.presence || [ drive_item.effective_storage_key, drive_item.file_size ].join(":")
      Digest::SHA256.hexdigest(source.to_s).first(16)
    end
  end
end
