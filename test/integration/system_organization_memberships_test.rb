require "test_helper"

class SystemOrganizationMembershipsTest < ActionDispatch::IntegrationTest
  setup do
    @organization = organizations(:one)
    @member = users(:one)
    @membership = @member.organization_memberships.find_by!(organization: @organization)
    @base = "/api/v1/system_admin/organizations/#{@organization.id}/memberships"
    @admin = User.create!(email: "system-memberships@example.test", password: "password123", role: :system_admin)
  end

  test "システム管理者は所属だけを変更でき、対象組織とアカウントは固定する" do
    sign_in_with_magic_link(@admin)
    get @base
    assert_response :ok
    assert_equal @membership.id, response.parsed_body.fetch("data").sole.fetch("id")

    other_path = "/api/v1/system_admin/organizations/#{organizations(:two).id}/memberships/#{@membership.id}"
    patch other_path, params: { membership: { role: "organization_admin" } }
    assert_response :not_found

    patch "#{@base}/#{@membership.id}", params: { membership: { role: "system_admin" } }
    assert_response :unprocessable_content

    assert_no_changes -> { @member.reload.attributes } do
      patch "#{@base}/#{@membership.id}", params: {
        membership: { role: "organization_admin", status: "suspended", user_id: @admin.id }
      }
      assert_response :ok
    end
    assert_equal "organization_admin", @membership.reload.role
    assert @membership.suspended?
    assert_equal @member.id, @membership.user_id
    assert @organization.operation_logs.exists?(operation_type: "organization.membership_updated", actor_user: @admin)
  end

  test "組織管理者は所属変更不可。停止中の所属は旧 Drive URL でも利用できない" do
    @membership.organization_admin!
    sign_in_with_magic_link(@member)
    get @base
    assert_response :forbidden
    patch "#{@base}/#{@membership.id}", params: { membership: { status: "suspended" } }
    assert_response :forbidden
    assert @membership.reload.active?

    @membership.suspended!
    get api_v1_drive_items_url
    assert_response :not_found
    get api_v1_organization_drive_items_url(@organization)
    assert_response :not_found
    post api_v1_external_shares_url, params: { external_share: { drive_item_ids: [ drive_items(:child_file).id ] } }
    assert_response :not_found
    get api_v1_me_url
    assert_response :ok
    assert_empty response.parsed_body.fetch("memberships")
  end
end
