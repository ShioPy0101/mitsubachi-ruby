require "test_helper"

class FeatureFlagsApiTest < ActionDispatch::IntegrationTest
  setup do
    @organization = organizations(:one)
    @member = users(:one)
    @membership = @member.active_membership_for(@organization)
    @base_path = "/api/v1/organizations/#{@organization.id}"
    @system_path = "/api/v1/system_admin/organizations/#{@organization.id}/feature_flags"
  end

  test "組織管理者は提供範囲を変更できず、別組織の設定も取得できない" do
    @membership.update!(role: :organization_admin)
    sign_in_with_magic_link(@member)
    patch "#{@system_path}/audio_search", params: { enabled: true }, as: :json
    assert_response :forbidden
    get "/api/v1/organizations/#{organizations(:two).id}/feature_flags"
    assert_response :not_found
  end

  test "既定値を上書きでき、緊急停止は上書きより優先される" do
    admin = users(:two)
    admin.update!(role: :system_admin)
    sign_in_with_magic_link(admin)
    post "/api/v1/system_admin/feature_flags", params: { key: "sample_feature", default_enabled: true }, as: :json
    assert_response :created
    evaluator = FeatureFlags::Evaluator.new(organization: @organization)
    assert evaluator.enabled?("sample_feature")
    assert_not evaluator.enabled?("missing_feature")

    assert_difference -> { OperationLog.where(operation_type: "feature_flag.organization_updated", actor_user_id: admin.id).count } do
      patch "#{@system_path}/sample_feature", params: { enabled: false }, as: :json
      assert_response :ok
    end
    assert_not evaluator.enabled?("sample_feature")
    patch "#{@system_path}/sample_feature", params: { enabled: nil }, as: :json
    assert_response :ok
    assert evaluator.enabled?("sample_feature")
    patch "#{@system_path}/sample_feature", params: { enabled: true }, as: :json
    patch "/api/v1/system_admin/feature_flags/sample_feature", params: { emergency_disabled: true }, as: :json
    assert_response :ok
    assert_not evaluator.enabled?("sample_feature")
    get "#{@base_path}/feature_flags"
    assert_response :ok
    assert_equal false, response.parsed_body.dig("data", "flags", "sample_feature")
  end

end
