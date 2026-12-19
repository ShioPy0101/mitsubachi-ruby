ENV["RAILS_ENV"] ||= "test"
ENV["EMAIL_IDENTITY_HMAC_KEY"] = "test-only-email-hmac-key-never-use-in-production"
ENV["EMAIL_ENCRYPTION_KEY"] = "test-only-email-encryption-key-never-use-in-production"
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

    # fixtureの入力値はテスト側が知っており、アプリの永続モデルから復元しない。
    def email_for(user)
      return user.email if user.email.present?
      return "test1@example.com" if user.id == users(:one).id
      return "test2@example.com" if user.id == users(:two).id

      raise "Provide the original input email explicitly in this test"
    end

    # 鍵の設定をテスト内だけ差し替える。nil は未設定を表す。
    def with_env(values)
      previous = values.keys.index_with { |name| ENV[name] }
      values.each { |name, value| ENV[name] = value }
      yield
    ensure
      previous&.each { |name, value| ENV[name] = value }
    end

    # Add more helper methods to be used by all tests here...

    # 組織に専用の AI利用ポリシーを割り当てて変更する。options は旧来の processing_options と同じ形で、
    # 指定すると置き換える（省略したキーは既定値）。利用許可・方式・補正はポリシーへ、音声処理の調整値は
    # 組織の設定へ書く。上限を渡すと利用量制限を有効にする。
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
        setting = organization.ai_material_tenant_setting || organization.build_ai_material_tenant_setting
        setting.update!(processing_options: options.except(*AiMaterials::ProcessingOptions::POLICY_KEYS))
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
      email: email_for(user),
      token: Digest::SHA256.hexdigest(raw_token),
      expires_at: 15.minutes.from_now,
      purpose: "login"
    )

    post api_v1_auth_verify_url, params: { token: raw_token }
    assert_response :ok
  end
end
