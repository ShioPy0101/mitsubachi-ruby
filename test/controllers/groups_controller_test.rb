require "test_helper"

class GroupsControllerTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:one)
    @organization = organizations(:one)
  end

  test "member can view own group without member emails" do
    sign_in @user

    get api_v1_group_url

    assert_response :ok
    data = response.parsed_body.fetch("data")
    assert_equal @organization.name, data.fetch("name")
    assert_equal @organization.description, data.fetch("description")
    members = data.fetch("members")
    assert_includes members.pluck("display_name"), "User One"
    assert_not_includes response.body, email_for(@user)
    assert_not_includes response.body, users(:two).display_name
  end

  test "the group summary counts the same active memberships as the member list" do
    OrganizationMembership.create!(organization: @organization, user: users(:two), status: :suspended)
    sign_in @user
    get api_v1_organization_group_url(@organization)
    assert_response :ok
    data = response.parsed_body.fetch("data")
    assert_equal 1, data.fetch("member_count")
    assert_equal [ @user.id ], data.fetch("members").pluck("id")
  end

  test "member cannot update group" do
    sign_in @user

    patch api_v1_group_url, params: { group: { name: "New group" } }

    assert_response :forbidden
    assert_equal @organization.name, @organization.reload.name
  end

  test "former organization admin cannot update group" do
    @user.active_membership_for(@organization).update!(role: :organization_admin)
    sign_in @user

    patch api_v1_group_url, params: { group: { name: "New group" } }

    assert_response :forbidden
    assert_equal @organization.name, @organization.reload.name
  end

  test "system admin can update group and audit event is recorded" do
    @user.update!(role: :system_admin)
    sign_in @user

    assert_difference "OperationLog.where(operation_type: 'organization.settings_updated').count", 1 do
      patch api_v1_group_url, params: { group: { name: "New group", description: "Updated" } }
    end

    assert_response :ok
    assert_equal "New group", @organization.reload.name
    assert_equal "Updated", @organization.description
  end
end
