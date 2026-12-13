require "test_helper"

class AiMaterialSettingsApiTest < ActionDispatch::IntegrationTest
  setup do
    @organization = organizations(:one)
    @member = users(:one)
    @membership = @member.active_membership_for(@organization)
    @base_path = "/api/v1/organizations/#{@organization.id}"
    @system_path = "/api/v1/system_admin/organizations/#{@organization.id}/feature_flags"
  end

  test "AIアップロードを権限と実ファイルの種類で検査する" do
    sign_in_with_magic_link(@member)
    post "#{@base_path}/ai_audio_uploads"
    assert_response :forbidden

    @membership.create_ai_material_membership_setting!(enabled: true, can_upload: true)
    @organization.create_ai_material_tenant_setting!(processing_options: { "enabled" => true })
    Tempfile.create([ "fake-audio", ".mp3" ]) do |file|
      file.write("this file is not audio")
      file.flush
      upload = Rack::Test::UploadedFile.new(file.path, "audio/mpeg")
      assert_no_difference "DriveItem.count" do
        post "#{@base_path}/ai_audio_uploads", params: { file: upload, name: "fake-audio" }
        assert_response :unsupported_media_type
      end
    end

    Tempfile.create([ "source", ".wav" ]) do |file|
      file.binmode
      samples = "\0" * 160
      wave = "RIFF" + [ 36 + samples.bytesize ].pack("V") + "WAVEfmt " +
        [ 16, 1, 1, 8000, 16000, 2, 16 ].pack("VvvVVvv") +
        "data" + [ samples.bytesize ].pack("V") + samples
      file.write(wave)
      file.flush
      upload = Rack::Test::UploadedFile.new(file.path, "audio/wav")
      assert_difference "DriveItem.count" do
        post "#{@base_path}/ai_audio_uploads", params: { file: upload, name: "source" }
        assert_response :created
      end
      item = @organization.drive_items.find(response.parsed_body.fetch("id"))
      assert_equal Digest::SHA256.hexdigest(wave), item.file_hash
    end
  end

  test "システム管理者は提供済みの利用権限だけを対象組織の所属に付与できる" do
    @membership.update!(role: :organization_admin)
    sign_in_with_magic_link(@member)
    path = "/api/v1/system_admin/organizations/#{@organization.id}/members/#{@member.id}/ai_material_settings"
    patch path, params: { enabled: true }, as: :json
    assert_response :forbidden

    admin = users(:two)
    admin.update!(role: :system_admin)
    sign_in_with_magic_link(admin)
    @organization.create_ai_material_tenant_setting!(processing_options: { "enabled" => true })
    patch path, params: { enabled: true, can_upload: true }, as: :json
    assert_response :ok
    assert_equal true, response.parsed_body.dig("data", "permissions", "can_upload")
    assert_not response.parsed_body.fetch("data").key?("limits")

    patch path, params: { limits: { summary_daily_requests: 0 }, can_upload: false }, as: :json
    assert_response :bad_request
    assert @membership.reload.ai_material_membership_setting.can_upload?
  end
end
