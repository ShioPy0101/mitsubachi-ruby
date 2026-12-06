class Api::V1::AiAudioUploadsController < Api::V1::DriveItemsController
  MAX_AUDIO_BYTES = 100.megabytes
  AUDIO_TYPES = {
    "mp3" => %w[audio/mpeg],
    "wav" => %w[audio/x-wav audio/wav],
    "flac" => %w[audio/flac audio/x-flac]
  }.freeze

  before_action :authorize_audio_upload!

  def create
    file = params[:file]
    unless file.is_a?(ActionDispatch::Http::UploadedFile)
      return render_api_error(:invalid_file, "音声ファイルを指定してください", status: :unprocessable_content)
    end
    if file.size > [ MAX_AUDIO_BYTES, Rails.configuration.x.max_upload_size_bytes ].min
      return render_api_error(:payload_too_large, "音声ファイルが上限を超えています", status: :content_too_large)
    end

    extension = get_extension_from_filename(file.original_filename)
    actual_type = Marcel::MimeType.for(file.tempfile)
    file.tempfile.rewind
    unless AUDIO_TYPES.fetch(extension, []).include?(actual_type)
      return render_api_error(:unsupported_audio, "MP3、WAV、FLACの音声ファイルを指定してください", status: :unsupported_media_type)
    end

    # Driveの登録・監査処理を共有する。AIの入口では置換など既存素材を変更するパラメータを受け付けない。
    permitted = %w[controller action organization_id name parent_id file]
    (params.keys - permitted).each { |key| params.delete(key) }
    params[:item_type] = "file"
    super
  end

  private

  def authorize_audio_upload!
    policy = AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization)
    return if policy.allowed?(:upload)

    render_api_error(:forbidden, "音声素材をアップロードできません", status: :forbidden)
  end

  def normalized_upload_id
    # 通常DriveのアップロードIDをAI用APIから指定できないよう、別のIDを発行する。
    @normalized_upload_id ||= SecureRandom.uuid
  end
end
