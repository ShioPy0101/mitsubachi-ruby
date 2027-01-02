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

  test "システム管理者のファイルアクセスは組織への所属と閲覧権限に応じて公開する" do
    item = drive_items(:child_file)
    actor = create_system_admin("actor")
    actor.organization_memberships.create!(organization: @other, role: :member, status: :active)
    hidden = DriveItemAccessLog::ACTIONS.map { |action| create_access(@organization, item, actor, action: action, actor_system_admin: true) }
    affiliated_actor = create_system_admin("affiliated-actor")
    affiliation = affiliated_actor.organization_memberships.create!(organization: @organization, role: :member, status: :active)
    affiliated = create_access(@organization, item, affiliated_actor, actor_system_admin: true)
    # 当時の権限が不明な履歴は、現在の role が system_admin でも推測で隠さない。
    unknown = create_access(@organization, item, actor)
    member_access = create_access(@organization, item, @user, actor_system_admin: false)
    share = @organization.external_shares.create!(created_by_user: @user, name: "共有", token_digest: SecureRandom.hex(32))
    shared = @organization.drive_item_access_logs.create!(
      actor_kind: "external_share", external_share: share, drive_item: item, action: "download", actor_system_admin: false,
      occurred_at: Time.current, ip_address: "203.0.113.31", request_id: "shared"
    )
    other_tenant = create_access(@other, drive_items(:two), actor, actor_system_admin: true)
    visible = [ unknown, member_access, shared, drive_item_access_logs(:one) ].map(&:id)

    sign_in_with_magic_link(@user)
    ids = [ 1, 2 ].flat_map do |page|
      get "#{@path}/drive_item_access_logs", params: { page: page, per_page: 3 }
      assert_response :ok
      assert_equal [ 4, 2 ], response.parsed_body.fetch("meta").values_at("total_count", "total_pages")
      response.parsed_body.fetch("data").pluck("id")
    end
    assert_equal visible.sort, ids.sort

    # 実行者の降格は過去の履歴の公開範囲を変えない。
    actor.update!(role: :member)
    get "#{@path}/drive_item_access_logs"
    assert_equal visible.sort, response.parsed_body.fetch("data").pluck("id").sort

    # 閲覧者の権限は、同じセッションのまま取得時点の値で判定する。
    @user.update!(role: :system_admin)
    get "#{@path}/drive_item_access_logs"
    organization_ids = visible + [ affiliated.id ]
    assert_equal organization_ids.sort, response.parsed_body.fetch("data").pluck("id").sort
    assert_equal organization_ids.size, response.parsed_body.dig("meta", "total_count")

    # 所属の有無は現在の状態で判定する。停止中の所属は残るが、招待中・退会・除名は所属外とする。
    %i[suspended invited left removed].each do |status|
      affiliation.update!(status: status)
      expected_ids = status == :suspended ? organization_ids : visible
      get "#{@path}/drive_item_access_logs", params: { per_page: 3 }
      assert_response :ok
      assert_equal expected_ids.size, response.parsed_body.dig("meta", "total_count")
      assert_equal 2, response.parsed_body.dig("meta", "total_pages")
      ids = response.parsed_body.fetch("data").pluck("id")
      get "#{@path}/drive_item_access_logs", params: { per_page: 3, page: 2 }
      assert_response :ok
      assert_equal expected_ids.sort, (ids + response.parsed_body.fetch("data").pluck("id")).sort
    end

    get api_v1_admin_drive_item_access_logs_url, params: { per_page: 100 }
    assert_empty (organization_ids + hidden.map(&:id) + [ other_tenant.id ]) - response.parsed_body.fetch("data").pluck("id")

    @user.update!(role: :member)
    get "#{@path}/drive_item_access_logs"
    assert_equal visible.sort, response.parsed_body.fetch("data").pluck("id").sort

    @membership.update!(role: :member)
    get "#{@path}/drive_item_access_logs"
    assert_response :not_found
  end

  test "システム管理者の全操作を組織管理者のログから件数とページを含めて除外する" do
    item = drive_items(:one)
    actor = create_system_admin("operation-actor")
    share = @organization.external_shares.create!(created_by_user: actor, name: "共有", token_digest: SecureRandom.hex(32))
    hidden = [
      create_operation(@organization, "drive_item.download_folder", item, actor: actor),
      create_operation(@organization, "drive_item.deleted", item, actor: actor),
      create_operation(@organization, "external_share.created", share, actor: actor)
    ]
    # 旧ログには権限のスナップショットがない。現在の管理者の操作は非公開にする。
    legacy = create_operation(@organization, "external_share.created", share, actor: actor)
    legacy.update!(metadata: legacy.metadata.except("actor_system_admin"))
    hidden << legacy

    promoted = users(:two)
    promoted.update!(role: :member)
    before_promotion = create_operation(@organization, "drive_item.created", item, actor: promoted)
    promoted.update!(role: :system_admin)
    visible = [
      create_operation(@organization, "drive_item.download_folder", item),
      create_operation(@organization, "external_share.created", share),
      before_promotion
    ]
    visible << OperationLogs::Recorder.record!(
      organization: @organization, operation_type: "external_share.opened", target: share, actor_external_share: share
    )
    old_member = create_operation(@organization, "drive_item.created", item)
    old_member.update!(metadata: old_member.metadata.except("actor_system_admin"))
    visible << old_member
    foreign = create_operation(@other, "drive_item.created", drive_items(:two), actor: actor)

    sign_in_with_magic_link(@user)
    ids = [ 1, 2 ].flat_map do |page|
      get "#{@path}/operation_logs", params: { page: page, per_page: 3 }
      assert_response :ok
      assert_equal [ 5, 2 ], response.parsed_body.fetch("meta").values_at("total_count", "total_pages")
      response.parsed_body.fetch("data").pluck("id")
    end
    assert_equal visible.map(&:id).sort, ids.sort

    # 降格後も記録済みの権限と旧ログの管理者履歴を引き続き考慮する。
    actor.update!(role: :member)
    OperationLogs::Recorder.record!(
      operation_type: "user.updated", actor_user: promoted, target: actor,
      changes: { role: [ "system_admin", "member" ] }
    )
    get "#{@path}/operation_logs"
    assert_response :ok
    assert_equal visible.map(&:id).sort, response.parsed_body.fetch("data").pluck("id").sort

    @user.update!(role: :system_admin)
    get "#{@path}/operation_logs"
    assert_response :ok
    assert_equal (visible + hidden).map(&:id).sort, response.parsed_body.fetch("data").pluck("id").sort
    get api_v1_admin_operation_logs_url, params: { per_page: 100 }
    assert_response :ok
    assert_empty (visible + hidden + [ foreign ]).map(&:id) - response.parsed_body.fetch("data").pluck("id")

    @user.update!(role: :member)
    get "#{@path}/operation_logs"
    assert_response :ok
    assert_equal visible.map(&:id).sort, response.parsed_body.fetch("data").pluck("id").sort
  end

  test "タグの改名・削除・付与の履歴を、対象組織の分だけタグ名とともに返す" do
    renamed = @organization.tags.create!(name: "車内放送")
    deleted = @organization.tags.create!(name: "使わないタグ", deleted_at: Time.current)
    foreign = @other.tags.create!(name: "他組織のタグ")
    logs = {
      create_operation(@organization, "tag.updated", renamed) => "車内放送",
      create_operation(@organization, "tag.deleted", deleted) => "使わないタグ",
      # 複数のファイルをまとめて扱う操作なので、単一の対象を持たない。
      create_operation(@organization, "drive_item.tags_updated", nil) => nil
    }
    create_operation(@other, "tag.updated", foreign)
    # 対象の ID が他組織のタグを指していても、名前を返さない。
    logs[create_operation(@organization, "tag.updated", foreign)] = nil

    sign_in_with_magic_link(@user)
    get "#{@path}/operation_logs"

    assert_response :ok
    rows = response.parsed_body.fetch("data")
    assert_equal logs.to_h { |log, name| [ log.id, [ log.operation_type, name ] ] },
      rows.to_h { |row| [ row.fetch("id"), row.values_at("operation_type", "target_name") ] }
    assert_not_includes response.body, "他組織のタグ"
  end

  test "昇格の記録が無いシステム管理者を API で降格しても旧ログを公開しない" do
    actor = create_system_admin("unrecorded-admin")
    legacy = create_legacy_operation(actor)

    sign_in_with_magic_link(create_system_admin("operator"))
    patch api_v1_admin_user_url(actor), params: { user: { role: "member" } }
    assert_response :ok
    assert actor.reload.member?
    log = OperationLog.find_by!(operation_type: "user.updated", target_type: "User", target_id: actor.id)
    assert_equal [ "system_admin", "member" ], log.change_set["role"]

    assert_operation_hidden_from_organization_admin(legacy)
  end

  test "監査ログを残せなければ降格を取り消し、旧ログを公開しない" do
    actor = create_system_admin("unrecorded-admin")
    legacy = create_legacy_operation(actor)

    sign_in_with_magic_link(create_system_admin("operator"))
    original = OperationLogs::Recorder.method(:record!)
    OperationLogs::Recorder.define_singleton_method(:record!) { |**| nil }
    begin
      patch api_v1_admin_user_url(actor), params: { user: { role: "member" } }
    ensure
      OperationLogs::Recorder.define_singleton_method(:record!, original)
    end
    assert_response :internal_server_error
    assert_equal "audit_failed", response.parsed_body.dig("error", "code")
    assert actor.reload.system_admin?

    assert_operation_hidden_from_organization_admin(legacy)
  end

  private

  # 権限のスナップショットを保存する前の操作履歴を再現する。
  def create_legacy_operation(actor)
    log = create_operation(@organization, "drive_item.created", drive_items(:one), actor: actor)
    log.update!(metadata: log.metadata.except("actor_system_admin"))
    log
  end

  def assert_operation_hidden_from_organization_admin(log)
    reset!
    sign_in_with_magic_link(@user)
    get "#{@path}/operation_logs", params: { per_page: 100 }
    assert_response :ok
    assert_not_includes response.parsed_body.fetch("data").pluck("id"), log.id
  end

  def create_system_admin(name)
    User.create!(email: "#{name}@example.test", display_name: name, password: "password123", role: :system_admin)
  end

  def create_operation(organization, type, target, actor: @user, metadata: { internal: "private" })
    OperationLogs::Recorder.record!(
      organization: organization, operation_type: type, target: target, actor_user: actor,
      metadata: metadata, changes: { email: [ "private@example.test", nil ] }
    )
  end

  def create_access(organization, item, actor, action: "download", actor_system_admin: nil)
    organization.drive_item_access_logs.create!(
      user: actor, drive_item: item, occurred_at: Time.current, action: action, actor_system_admin: actor_system_admin,
      ip_address: "203.0.113.30", request_id: "private", metadata: { internal: "private" }
    )
  end
end
