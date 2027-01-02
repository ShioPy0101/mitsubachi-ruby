# Be sure to restart your server when you modify this file.

# Configure parameters to be partially matched (e.g. passw matches password) and filtered from the log file.
# Use this to limit dissemination of sensitive information.
# See the ActiveSupport::ParameterFilter documentation for supported notations and behaviors.
Rails.application.config.filter_parameters += [
  :passw, :email, :secret, :token, :_key, :crypt, :salt, :certificate, :otp, :ssn, :cvv, :cvc,
  :authorization, :cookie, :csrf, :authenticity_token, :magic_link_token, :invite_code, /\Ainvite\z/,
  :password, :generated_password, :token, :raw_token
]

# Inference content is user data. Keep it out of HTTP and SQL logs.
Rails.application.config.filter_parameters += [ /\A(?:transcription|corrected_transcription|transcription_segments|summary)\z/ ]

# Discord の OAuth のコールバックで受け取る認可コードと照合値。
Rails.application.config.filter_parameters += [ /\Acode\z/, /\Astate\z/ ]

# 紹介リンクの経路。識別子から、誰のリンクで登録したかをログの上でたどれないようにする。
Rails.application.config.filter_parameters += [ :referral_route ]

# 通知の送信先と鍵。URL を知っていれば、その端末に届く要求を送れる。
Rails.application.config.filter_parameters += [ /\Aendpoint\z/, /\Ap256dh\z/, /\Aauth\z/ ]
