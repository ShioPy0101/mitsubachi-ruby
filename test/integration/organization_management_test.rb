require "test_helper"

class OrganizationManagementTest < ActionDispatch::IntegrationTest
  setup do
    @organization = organizations(:one)
    @other = organizations(:two)
    @user = users(:one)
    @user.update!(role: :member)
    @membership = @user.organization_memberships.find_by!(organization: @organization)
    @membership.update!(role: :organization_admin, status: :active)
    @path = "/api/v1/organization_management/organizations/#{@organization.id}"
  end

  test "組織管理は URL の有効な管理者所属に限定する" do
    get @path
    assert_response :unauthorized

    @user.organization_memberships.find_or_create_by!(organization: @other).update!(role: :member, status: :active)
    sign_in_with_magic_link(@user)
    get @path, params: { organization_id: @other.id }
    assert_response :ok
    assert_equal @organization.id, response.parsed_body.dig("data", "id")

    get "/api/v1/organization_management/organizations/#{@other.id}/operation_logs"
    assert_response :not_found
    assert_equal "指定されたリソースが見つかりません", response.parsed_body.dig("error", "message")
    @membership.suspended!
    get @path
    assert_response :not_found

    @membership.update!(role: :member, status: :active)
    @user.update!(role: :organization_admin)
    get @path
    assert_response :not_found
  end

  test "組織を横断する一覧は、組織管理では提供せずシステム管理だけに残す" do
    admin = User.create!(email: "admin-list@example.test", password: "password123", role: :system_admin)
    [ @user, admin ].each do |user|
      sign_in_with_magic_link(user)
      get "/api/v1/organization_management/organizations"
      assert_response :not_found
    end
    get "/api/v1/admin/organizations"
    assert_response :ok
    assert_includes response.parsed_body.fetch("data").pluck("id"), @other.id
  end

  test "名称の変更を監査し、アカウントと所属を変更できない" do
    sign_in_with_magic_link(@user)
    original_description = @organization.description
    patch @path, params: { organization: { name: "新しい組織名", description: "更新不可" } }
    assert_response :ok
    assert_equal original_description, @organization.reload.description
    log = @organization.operation_logs.find_by!(operation_type: "organization.settings_updated", actor_user: @user)
    assert_equal "新しい組織名", log.change_set.fetch("name").last

    assert_no_changes -> { @user.reload.attributes } do
      patch api_v1_admin_user_url(@user), params: { user: { email: "changed@example.test", role: :system_admin } }
      assert_response :forbidden
      patch suspend_api_v1_organization_admin_user_url(@organization, @user)
      assert_response :forbidden
    end

    post "#{@path}/members", params: { user_id: @user.id }
    assert_response :not_found
  end

  test "システム管理権限は所属に依存せず停止アカウントは拒否する" do
    admin = User.create!(email: "admin-no-organization@example.test", password: "password123", role: :system_admin)
    sign_in_with_magic_link(admin)
    get api_v1_me_url
    assert_response :ok
    assert_empty response.parsed_body.fetch("memberships")
    get api_v1_admin_dashboard_url
    assert_response :ok

    assert_no_difference "OrganizationMembership.count" do
      get @path
      assert_response :ok
      patch @path, params: { organization: { name: "システム管理者による変更" } }
      assert_response :ok
    end

    membership = admin.organization_memberships.create!(organization: @organization, role: :member, status: :suspended)
    assert_no_changes -> { membership.reload.attributes } do
      get "#{@path}/members"
      assert_response :ok
      get "/api/v1/organization_management/organizations/#{@other.id}"
      assert_response :ok
    end

    admin.update!(suspended_at: Time.current)
    get @path
    assert_response :unauthorized
  end

  test "監査 API は同一組織の許可したイベントと表示項目を返す" do
    item = drive_items(:child_file)
    visible = create_operation(@organization, "drive_item.created", item)
    create_operation(@organization, "user.email_changed", item)
    create_operation(@other, "drive_item.created", drive_items(:two))
    unrelated_target = create_operation(@organization, "drive_item.created", drive_items(:two), actor: users(:two))

    access = create_access(@organization, item, @user)
    create_access(@other, drive_items(:two), users(:two))

    sign_in_with_magic_link(@user)
    get "#{@path}/members"
    assert_response :ok
    member = response.parsed_body.fetch("data").find { |row| row["id"] == @membership.id }
    assert_equal %w[display_name id joined_at role status], member.keys.sort
    assert_equal "organization_admin", member["role"]

    get "#{@path}/operation_logs", params: { organization_id: @other.id }
    assert_response :ok
    rows = response.parsed_body.fetch("data")
    assert_equal [ visible.id, unrelated_target.id ].sort, rows.pluck("id").sort
    row = rows.find { |entry| entry["id"] == visible.id }
    assert_equal %w[actor_kind actor_name id occurred_at operation_type result target_name], row.keys.sort
    assert_equal item.filename, row["target_name"]
    assert_nil rows.find { |entry| entry["id"] == unrelated_target.id }["target_name"]
    assert_nil rows.find { |entry| entry["id"] == unrelated_target.id }["actor_name"]

    get "#{@path}/drive_item_access_logs"
    assert_response :ok
    row = response.parsed_body.fetch("data").find { |entry| entry["id"] == access.id }
    assert_equal [ access.id, drive_item_access_logs(:one).id ].sort, response.parsed_body.fetch("data").pluck("id").sort
    assert_equal access.id, row["id"]
    assert_equal %w[action actor_kind actor_name filename id occurred_at], row.keys.sort
    assert_equal item.filename, row["filename"]
  end

  private

  def create_operation(organization, type, target, actor: @user)
    OperationLogs::Recorder.record!(
      organization: organization, operation_type: type, target: target, actor_user: actor,
      metadata: { internal: "private" }, changes: { email: [ "private@example.test", nil ] }
    )
  end

  def create_access(organization, item, actor)
    organization.drive_item_access_logs.create!(
      user: actor, drive_item: item, occurred_at: Time.current, action: "download",
      ip_address: "203.0.113.30", request_id: "private", metadata: { internal: "private" }
    )
  end
end
