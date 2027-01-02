ENV["RAILS_ENV"] ||= "test"
require_relative "../config/environment"
require "rails/test_help"
require "devise"
require "digest"
require "securerandom"

module ActiveSupport
  class TestCase
    # Run tests in parallel with specified workers
    parallelize(workers: :number_of_processors)

    # parallel test は DB を worker ごとに分ける一方、filesystem は共有する。
    # 各 test DB で同じ DriveItem ID が採番されても purge が他workerのcacheを
    # 消さないよう、Preview の派生cacheだけをworker単位に分離する。
    parallelize_setup do |worker|
      Rails.configuration.x.media_preview_root = DriveItem.storage_root.join(
        "previews",
        "test-worker-#{worker}"
      )
    end

    # Setup all fixtures in test/fixtures/*.yml for all tests in alphabetical order.
    fixtures :all

    # Add more helper methods to be used by all tests here...

    def push_subscription_attributes(endpoint: "https://fcm.googleapis.com/fcm/send/device")
      { endpoint: endpoint, p256dh: PushNotifications::Vapid.generate[:public_key], auth: PushNotifications::Vapid.encode("a" * 16) }
    end

    # 通知の鍵を、ブロックの間だけ設定する。テストはプロセスごとに並列なので、他のテストには影響しない。
    def with_vapid
      keys = PushNotifications::Vapid.generate
      values = { "VAPID_PUBLIC_KEY" => keys[:public_key], "VAPID_PRIVATE_KEY" => keys[:private_key], "VAPID_SUBJECT" => "mailto:admin@example.com" }
      saved = ENV.to_h.slice(*values.keys)
      ENV.update(values)
      yield keys
    ensure
      values.each_key { |name| ENV[name] = saved[name] }
    end

    # 組織に専用の AI利用ポリシーを割り当てて変更する。options は旧来の processing_options と同じ形で、
    # 指定すると置き換える（省略したキーは既定値）。上限を渡すと利用量制限を有効にする。
    def configure_ai!(organization, options = nil, provider: nil, **limits)
      policy = organization.ai_usage_policy
      unless policy.name == "test-#{organization.id}"
        policy = AiUsagePolicy.create!(policy.attributes.except("id", "created_at", "updated_at", "lock_version")
          .merge("name" => "test-#{organization.id}", "default_policy" => false))
        organization.update!(ai_usage_policy: policy)
      end
      cloud = ->(current) { (provider || current) == "gemini_transcribe" ? "gemini" : "whisper" }
      attributes = {}
      if options
        options = options.stringify_keys
        merged = AiMaterials::ProcessingOptions::DEFAULTS.merge(options)
        method = merged["transcription"] == "cloud" ? cloud.call(policy.cloud_transcription_provider) : merged["transcription"]
        attributes.merge!(ai_enabled: merged["enabled"], transcription_method: method,
          cloud_correction: merged["gemini"] && method != "none")
        attributes[:audio_split_settings] = merged.slice(*AiMaterials::ProcessingOptions::SPLIT_DEFAULTS.keys)
      elsif provider && policy.transcription_method.in?(%w[whisper gemini])
        attributes[:transcription_method] = cloud.call(nil)
      end
      attributes.merge!(limits, usage_limits_enabled: true) if limits.any?
      policy.update!(attributes)
      organization.reload
      policy
    end
  end
end

class ActionDispatch::IntegrationTest
  include Devise::Test::IntegrationHelpers

  def sign_in_with_magic_link(user)
    raw_token = SecureRandom.urlsafe_base64(32)
    EmailAuthentication.create!(
      email: user.email,
      token: Digest::SHA256.hexdigest(raw_token),
      expires_at: 15.minutes.from_now,
      purpose: "login"
    )

    post api_v1_auth_verify_url, params: { token: raw_token }
    assert_response :ok
  end
end
