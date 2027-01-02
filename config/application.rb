require_relative "boot"

require "rails/all"

# Require the gems listed in Gemfile, including any gems
# you've limited to :test, :development, or :production.
Bundler.require(*Rails.groups)

module MitsubachiRuby
  class Application < Rails::Application
    # Initialize configuration defaults for originally generated Rails version.
    config.load_defaults 8.1

    initializer "mitsubachi.ai_collection_schema" do
      ActiveRecord::SchemaDumper.ignore_tables += %w[
        ai_audio_collection_reviews ai_browser_audio_runs ai_collection_schema_migrations
      ]
    end

    # Please, add to the `ignore` list any other `lib` subdirectories that do
    # not contain `.rb` files, or that should not be reloaded or eager loaded.
    # Common ones are `templates`, `generators`, or `middleware`, for example.
    config.autoload_lib(ignore: %w[assets tasks])

    # Configuration for the application, engines, and railties goes here.
    #
    # These settings can be overridden in specific environments using the files
    # in config/environments, which are processed later.
    #
    config.time_zone = "Tokyo"
    # config.eager_load_paths << Rails.root.join("extras")

    # Only loads a smaller set of middleware suitable for API only apps.
    # Middleware like session, flash, cookies can be added back manually.
    # Skip views, helpers and assets when generating a new resource.
    config.api_only = true

    # 期限の無い Cookie は、iOS のホーム画面のアプリを終了すると消えることがある。最後の利用から数えて保持する。
    # 応答のたびに期限を延ばし、暗号化した値の中の期限もサーバーが確かめる。
    config.session_store(
      :cookie_store,
      key: "_mitsubachi_ruby_session",
      expire_after: 14.days,
      httponly: true,
      same_site: :lax,
      secure: Rails.env.production?
    )
    config.middleware.use ActionDispatch::Cookies
    config.middleware.use config.session_store, config.session_options

    config.action_dispatch.default_headers.merge!(
      "X-Frame-Options" => "DENY",
      "X-Content-Type-Options" => "nosniff",
      "Referrer-Policy" => "no-referrer",
      "Permissions-Policy" => "camera=(), microphone=(), geolocation=()"
    )

    initializer "mitsubachi.ai_gateway_schema" do
      ActiveRecord::SchemaDumper.ignore_tables += %w[ai_gateway_settings ai_provider_quota_status]
    end

    config.x.file_storage_root = ENV.fetch("FILE_STORAGE_ROOT", Rails.root.join("storage").to_s)
    config.x.max_upload_size_bytes = ENV.fetch("MAX_UPLOAD_SIZE_BYTES", 10.gigabytes.to_s).to_i
    # MP3 の再生専用ファイル（派生 cache）の合計容量の上限と、変換後も残す disk の空き容量。
    config.x.media_playback_cache_max_bytes = ENV.fetch("MEDIA_PLAYBACK_CACHE_MAX_BYTES", 20.gigabytes.to_s).to_i
    config.x.media_playback_min_free_bytes = ENV.fetch("MEDIA_PLAYBACK_MIN_FREE_BYTES", 10.gigabytes.to_s).to_i
  end
end
