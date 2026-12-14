module AiMaterials
  class AudioSource
    TYPES = {
      "mp3" => %w[audio/mpeg],
      "wav" => %w[audio/x-wav audio/wav],
      "flac" => %w[audio/flac audio/x-flac]
    }.freeze
    MAX_BYTES = 100.megabytes

    class Unsupported < StandardError; end
    class TooLarge < StandardError; end

    def self.path!(item)
      raise Unsupported unless item.file? && DriveItem.valid_storage_key?(item.effective_storage_key)

      path = item.absolute_storage_path
      stat = path.lstat
      raise Unsupported unless stat.file? && stat.size.positive?
      raise TooLarge if stat.size > MAX_BYTES
      raise Unsupported unless TYPES.fetch(item.extension.to_s.downcase, []).include?(Marcel::MimeType.for(path))

      path.to_s
    rescue SystemCallError
      raise ActiveRecord::RecordNotFound
    end
  end
end
