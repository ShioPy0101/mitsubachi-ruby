module AiMaterials
  class AudioSource
    TYPES = {
      "mp3" => %w[audio/mpeg],
      "wav" => %w[audio/x-wav audio/wav],
      "flac" => %w[audio/flac audio/x-flac]
    }.freeze
    MP3_REQUIRED_TYPES = TYPES.except("mp3").freeze

    class Unsupported < StandardError; end
    class TooLarge < StandardError; end

    # 利用者が、送った後の音声を削除したか差し替えたか。システム起因の失敗と区別し、利用枠を返還しない。
    # 結果の保存を拒む条件にはファイルの欠損や権限の停止も含まれるので、利用者の操作だけをここで見分ける。
    def self.withdrawn?(organization, item_id, sha256)
      item = organization.drive_items.active.find_by(id: item_id)
      item.nil? || item.file_hash != sha256
    end

    # MP3 を強制する組織に保存できないファイル（WAV・FLAC）か。アップロードと組織をまたぐ移動の判定は、
    # 条件がずれないよう必ずここを通す。拡張子の偽装で通り抜けられないよう、拡張子と実データの種類の
    # どちらかが当てはまれば対象にする。画面が変換しない形式（MP2 など）まで拒むと利用者に直す手段が
    # 無いため、変換する形式だけを対象にする。実データを読めないときは SystemCallError を上げる。
    def self.mp3_required?(extension, path)
      MP3_REQUIRED_TYPES.key?(extension.to_s.downcase) || MP3_REQUIRED_TYPES.values.flatten.include?(detect_type(path))
    end

    # 先頭だけを見る判定では、ID3 タグを付けた WAV・FLAC が MP3 に、4GB を超える WAV（RF64・BW64）が
    # 不明な種類になる。ポリシーの判定ではタグの後ろの実データまで確かめる。
    def self.detect_type(path)
      File.open(path, "rb") do |file|
        header = file.read(10).to_s
        if header.start_with?("ID3") && header.bytesize == 10
          # ID3v2 の長さは、各バイトの下位 7 ビットだけを使う。末尾のフッターがあれば 10 バイト増える。
          size = header.byteslice(6, 4).bytes.reduce(0) { |sum, byte| (sum << 7) | (byte & 0x7f) }
          file.seek(10 + size + (header.getbyte(5).anybits?(0x10) ? 10 : 0))
          body = container_type(file.read(12).to_s)
          return body if body
        end
        file.rewind
        container_type(file.read(12).to_s)
      end || Marcel::MimeType.for(Pathname(path))
    end

    def self.container_type(bytes)
      return "audio/flac" if bytes.start_with?("fLaC")

      "audio/x-wav" if %w[RIFF RF64 BW64].include?(bytes.byteslice(0, 4)) && bytes.byteslice(8, 4) == "WAVE"
    end
    private_class_method :detect_type, :container_type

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
