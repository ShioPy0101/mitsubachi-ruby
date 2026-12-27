require "zlib"

module AiMaterials
  # 採用した文字起こしの、提供元から受け取ったままの応答。1時間の音声で数MBになるので、DB には入れず gzip のファイルに置く。
  #
  #   FILE_STORAGE_ROOT/ai_provider_answers/<UTCの日付>/<uuid>.json.gz
  #
  # 調査のためだけの控えで、処理はここを読まない。保存に失敗しても、文字起こしの結果は捨てない。
  # 日付ごとのディレクトリにするのは、DB の行を失ったファイルも、期限が来れば名前だけで見分けて消せるようにするため。
  module ProviderAnswerFile
    KEY = %r{\A\d{8}/[0-9a-f-]{36}\.json\.gz\z}
    MAX_PACKED_BYTES = 8.megabytes
    # Gateway が提供元から読む応答の上限（12MB）より大きければ、応答ではない。
    MAX_BYTES = 16.megabytes

    class Invalid < StandardError; end

    module_function

    # @param packed [String, nil] Gateway が gzip にして base64 で表した応答
    # @return [Hash, nil] 要求の行に残す控え。応答を受け取っていなければ nil。保存できなければ理由だけを持つ
    def store(packed)
      return if packed.nil?

      raise Invalid if !packed.is_a?(String) || packed.bytesize > MAX_PACKED_BYTES * 4 / 3 + 4

      data = packed.unpack1("m0")
      body = inflate(data)
      key = "#{Time.current.utc.strftime("%Y%m%d")}/#{SecureRandom.uuid}.json.gz"
      write(path(key), data)
      { "storage_key" => key, "bytes" => body.bytesize, "packed_bytes" => data.bytesize, "sha256" => Digest::SHA256.hexdigest(body) }
    rescue StandardError => error
      # 控えを残せないことで、受け取った文字起こしを失わないように、どの失敗もここで止める。
      Rails.logger.warn({ event: "ai_provider_answer.not_stored", error: error.class.name }.to_json)
      { "omitted" => "store_failed" }
    end

    # @return [String, nil] 応答。ファイルが無いか、保存したときの内容と違えば nil
    def read(saved)
      body = inflate(File.binread(path(saved["storage_key"])))
      body.force_encoding(Encoding::UTF_8) if Digest::SHA256.hexdigest(body) == saved["sha256"]
    rescue Invalid, Zlib::Error, SystemCallError
      nil
    end

    def exist?(saved)
      path(saved["storage_key"]).file?
    rescue Invalid
      false
    end

    def delete(saved)
      FileUtils.rm_f(path(saved["storage_key"])) if saved.is_a?(Hash) && saved["storage_key"]
    end

    # 指定の日より前のディレクトリを消す。行の保存に失敗したときなどに残ったファイルのため。
    # @return [Integer] 消したディレクトリの数
    def sweep(before:)
      return 0 unless root.directory?

      old = root.children.select { |child| child.directory? && !child.symlink? && child.basename.to_s.match?(/\A\d{8}\z/) && child.basename.to_s < before.strftime("%Y%m%d") }
      old.each { |directory| FileUtils.remove_entry_secure(directory) }
      old.size
    end

    def root
      DriveItem.storage_root.join("ai_provider_answers")
    end

    def path(key)
      raise Invalid unless key.is_a?(String) && key.match?(KEY)

      root.join(key)
    end

    # 展開した大きさを確かめながら読む。小さなデータが巨大に膨らむものを、メモリに載せる前に止める。
    def inflate(data)
      body = +"".b
      reader = Zlib::GzipReader.new(StringIO.new(data))
      while (chunk = reader.read(256.kilobytes))
        body << chunk
        raise Invalid if body.bytesize > MAX_BYTES
      end
      body
    ensure
      reader&.close
    end

    def write(target, data)
      FileUtils.mkdir_p(target.dirname, mode: 0o750)
      temporary = target.sub_ext(".tmp")
      File.open(temporary, File::WRONLY | File::CREAT | File::EXCL, 0o640) do |file|
        file.binmode
        file.write(data)
        file.fsync
      end
      File.rename(temporary, target)
    ensure
      FileUtils.rm_f(temporary) if temporary
    end
  end
end
