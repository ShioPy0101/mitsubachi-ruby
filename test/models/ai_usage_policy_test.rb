require "test_helper"

class AiUsagePolicyTest < ActiveSupport::TestCase
  test "new organizations get the default policy" do
    organization = Organization.create!(name: "new")

    assert_equal ai_usage_policies(:browser), organization.ai_usage_policy
  end

  test "an explicit policy is kept on create" do
    organization = Organization.create!(name: "new", ai_usage_policy: ai_usage_policies(:whisper))

    assert_equal ai_usage_policies(:whisper), organization.ai_usage_policy
  end

  test "maps the transcription method to the job snapshot" do
    assert_equal AiMaterials::ProcessingOptions::SPLIT_DEFAULTS.merge("enabled" => true, "transcription" => "browser", "gemini" => true), ai_usage_policies(:browser).processing_options
    assert_equal "cloud", ai_usage_policies(:whisper).processing_options["transcription"]
    assert_equal "whisper", ai_usage_policies(:whisper).cloud_transcription_provider
    assert_equal "cloud", ai_usage_policies(:gemini).processing_options["transcription"]
    assert_equal "gemini_transcribe", ai_usage_policies(:gemini).cloud_transcription_provider
    assert_equal AiMaterials::ProcessingOptions::SPLIT_DEFAULTS.merge("enabled" => false, "transcription" => "none", "gemini" => false), ai_usage_policies(:disabled).processing_options
  end

  test "limits apply only while enabled and are kept when disabled" do
    policy = ai_usage_policies(:whisper)
    policy.update!(summary_daily_requests: 5)
    assert_nil policy.enforced_limits

    policy.update!(usage_limits_enabled: true)
    assert_equal 5, policy.enforced_limits.fetch("summary_daily_requests")
    assert_nil policy.enforced_limits.fetch("summary_monthly_requests")

    policy.update!(usage_limits_enabled: false)
    assert_equal 5, policy.reload.summary_daily_requests
  end

  test "correction needs a transcription method" do
    policy = AiUsagePolicy.new(name: "x", ai_enabled: true, transcription_method: "none", cloud_correction: true)

    assert_not policy.valid?
  end

  test "proper noun correction is off by default and needs cloud correction" do
    policy = ai_usage_policies(:browser)
    assert_not policy.proper_noun_correction
    assert_not policy.processing_options.key?("proper_noun_correction")

    policy.update!(proper_noun_correction: true)
    assert_equal true, policy.processing_options["proper_noun_correction"]
    policy.ai_enabled = false
    assert_not policy.processing_options.key?("proper_noun_correction")
    policy.cloud_correction = false
    assert_not policy.valid?
    assert_includes policy.error_messages, "固有名詞補正は、クラウド補正・自動命名を使わないときは使えません"
  end

  test "a run keeps proper noun correction only when it corrects in the cloud" do
    ai_usage_policies(:browser).update!(proper_noun_correction: true)
    options = Struct.new(:options).new(ai_usage_policies(:browser).processing_options)
    run = ->(input) { AiMaterials::ProcessingOptions.for_run(options, input)["proper_noun_correction"] }
    browser = { "mode" => "standard", "model" => "auto" }

    assert_equal true, run.call(nil)
    assert_equal true, run.call(browser.merge("scope" => "full"))
    assert_nil run.call(browser.merge("scope" => "transcription"))
    assert_nil run.call("scope" => "split")
  end

  test "automatic tagging is off by default and rides on proper noun correction" do
    policy = ai_usage_policies(:browser)
    assert_not policy.auto_tagging
    policy.auto_tagging = true
    assert_not policy.valid?
    assert_includes policy.error_messages, "自動タグ付与は、固有名詞補正を使わないときは使えません"

    policy.update!(proper_noun_correction: true)
    assert_equal true, policy.processing_options["auto_tagging"]
    options = Struct.new(:options).new(policy.processing_options)
    browser = { "mode" => "standard", "model" => "auto" }
    assert_equal true, AiMaterials::ProcessingOptions.for_run(options, browser.merge("scope" => "full"))["auto_tagging"]
    assert_nil AiMaterials::ProcessingOptions.for_run(options, browser.merge("scope" => "transcription"))["auto_tagging"]
  end

  test "existing entry points stay as they were and batch is opt-in" do
    policy = ai_usage_policies(:browser)
    assert policy.processing_mode_enabled?("drive")
    assert_not policy.processing_mode_enabled?("batch")

    policy.update!(batch_processing_enabled: true)
    assert_equal [ true, true ], %w[drive batch].map { |mode| policy.processing_mode_enabled?(mode) }
    policy.update!(ai_enabled: false)
    assert_equal [ false, false ], %w[drive batch].map { |mode| policy.processing_mode_enabled?(mode) }
    assert_not policy.processing_mode_enabled?("other")
  end

  test "batch settings default to the database defaults and stay within what a request can carry" do
    policy = ai_usage_policies(:browser)
    assert_equal AiUsagePolicy.batch_setting_defaults, policy.batch_settings

    policy.batch_request_max_audio_ms = AiMaterials::BatchTranscription::MAXIMUM_MS + 1
    assert_not policy.valid?
    policy.batch_request_max_audio_ms = AiMaterials::BatchTranscription::MAXIMUM_MS
    assert policy.valid?
    policy.batch_max_sources = 0
    assert_not policy.valid?
  end

  test "zero batch submissions differs from no limit" do
    policy = ai_usage_policies(:browser)
    policy.update!(usage_limits_enabled: true)
    assert_nil policy.enforced_limits.fetch("batch_daily_submission_limit")
    policy.update!(batch_daily_submission_limit: 0)
    assert_equal 0, policy.enforced_limits.fetch("batch_daily_submission_limit")
  end

  test "rejects negative limits" do
    policy = ai_usage_policies(:whisper)
    policy.cloud_audio_daily_ms = -1

    assert_not policy.valid?
  end

  test "make_default! moves the default" do
    ai_usage_policies(:whisper).make_default!

    assert_equal ai_usage_policies(:whisper), AiUsagePolicy.default!
    assert_not ai_usage_policies(:browser).reload.default_policy
  end

  test "the default policy and policies in use cannot be destroyed" do
    assert_not ai_usage_policies(:browser).destroy
    assert_not ai_usage_policies(:disabled).destroy
    assert ai_usage_policies(:gemini).destroy
  end
end
