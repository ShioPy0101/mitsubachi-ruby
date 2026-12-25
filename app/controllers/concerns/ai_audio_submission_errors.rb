# AI素材整理の開始と、音声ジョブの操作に共通のエラー応答。
module AiAudioSubmissionErrors
  extend ActiveSupport::Concern

  included do
    rescue_from AiMaterials::StartSubmission::Rejected, with: ->(error) {
      render_api_error(error.code, error.message, status: error.status, details: error.details)
    }
    rescue_from AiMaterials::AudioSource::Unsupported, with: -> {
      render_api_error(:unsupported_audio, "MP3、WAV、FLACの音声ファイルを指定してください", status: :unsupported_media_type)
    }
    rescue_from AiMaterials::AudioSource::TooLarge, with: -> {
      render_api_error(:payload_too_large, "音声ファイルが上限を超えています", status: :content_too_large)
    }
    rescue_from AiMaterials::BrowserVad::Invalid, with: -> {
      render_api_error(:invalid_browser_vad, "発話区間または元音声の版を確認できません", status: :unprocessable_content)
    }
    rescue_from AiMaterials::ProcessingOptions::Invalid, with: -> {
      render_api_error(:invalid_audio_settings, "現在の組織で利用できる処理設定を選択してください", status: :unprocessable_content)
    }
  end
end
