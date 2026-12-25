require "test_helper"

class TagsApiTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:one)
    @organization = organizations(:one)
    @membership = @user.active_membership_for(@organization)
    @base = "/api/v1/organizations/#{@organization.id}"
    @file = drive_items(:child_file)
    @tag = @organization.tags.create!(name: "JR京都線")
    @other = @organization.tags.create!(name: "車内放送")
    @foreign_tag = organizations(:two).tags.create!(name: "他組織のタグ")
    sign_in_with_magic_link(@user)
  end

  test "一覧は名前で絞り込め、ゴミ箱と外した付与を除いたファイル数を返す" do
    deleted = drive_items(:deleted_report)
    attach(@tag, @file)
    attach(@tag, deleted)
    attach(@other, @file, removed_at: Time.current)

    get "#{@base}/tags"
    assert_response :ok
    assert_equal [ [ "JR京都線", 1 ], [ "車内放送", 0 ] ], response.parsed_body.fetch("data").map { |tag| tag.values_at("name", "file_count") }
    get "#{@base}/tags", params: { q: "ｊｒ京" }
    assert_equal [ @tag.id ], response.parsed_body.fetch("data").pluck("id")
    get "#{@base}/tags", params: { per_page: 1, page: 2 }
    assert_equal [ @other.id ], response.parsed_body.fetch("data").pluck("id")
    assert_equal({ "current_page" => 2, "per_page" => 1, "total_pages" => 2, "total_count" => 2 }, response.parsed_body.fetch("meta"))
    get "#{@base}/tags", params: { q: "%" }
    assert_empty response.parsed_body.fetch("data")
  end

  test "タグを新規作成する API は無い" do
    post "#{@base}/tags", params: { name: "新しいタグ" }, as: :json
    assert_response :not_found
    assert_not @organization.tags.exists?(name: "新しいタグ")
  end

  test "改名と削除は組織の管理者だけができる" do
    attach(@tag, @file)
    patch "#{@base}/tags/#{@tag.id}", params: { name: "京都線" }, as: :json
    assert_response :forbidden
    delete "#{@base}/tags/#{@tag.id}"
    assert_response :forbidden

    @membership.update!(role: :organization_admin)
    patch "#{@base}/tags/#{@tag.id}", params: { name: "京都線" }, as: :json
    assert_response :ok
    assert_equal({ "id" => @tag.id, "name" => "京都線", "file_count" => 1 }, response.parsed_body.fetch("data"))
    patch "#{@base}/tags/#{@tag.id}", params: { name: "車内放送" }, as: :json
    assert_response :conflict
    patch "#{@base}/tags/#{@tag.id}", params: { name: " " }, as: :json
    assert_response :unprocessable_content
    assert_equal "京都線", @tag.reload.name

    delete "#{@base}/tags/#{@tag.id}"
    assert_response :no_content
    assert @tag.reload.deleted_at
    assert_not DriveItemTag.exists?(tag_id: @tag.id)
    get "#{@base}/tags"
    assert_equal [ @other.id ], response.parsed_body.fetch("data").pluck("id")
    assert_equal %w[tag.deleted tag.updated], OperationLog.where(target_type: "Tag", target_id: @tag.id).pluck(:operation_type).sort
  end

  test "別の組織のタグは管理者でも読み書きできない" do
    @membership.update!(role: :organization_admin)
    patch "#{@base}/tags/#{@foreign_tag.id}", params: { name: "変更" }, as: :json
    assert_response :not_found
    delete "#{@base}/tags/#{@foreign_tag.id}"
    assert_response :not_found
    get "/api/v1/organizations/#{organizations(:two).id}/tags"
    assert_response :not_found
    assert_equal "他組織のタグ", @foreign_tag.reload.name
  end

  test "メンバーは複数のファイルにまとめて付与・解除でき、同じ指定を繰り返しても重ならない" do
    second = create_file("二つ目")
    2.times { update_tags([ @file.id, second.id ], add: [ @tag.id, @other.id ]) }
    assert_response :ok
    assert_equal 4, DriveItemTag.visible.manual.where(created_by_user_id: @user.id).count

    update_tags([ @file.id, second.id ], add: [ @other.id ], remove: [ @tag.id ])
    assert_equal [ @other.id ], @file.visible_drive_item_tags.reload.pluck(:tag_id)
    assert_equal 2, DriveItemTag.where(tag_id: @tag.id).where.not(removed_at: nil).count
    update_tags([ @file.id ], add: [ @tag.id ])
    assert_nil DriveItemTag.find_by!(drive_item_id: @file.id, tag_id: @tag.id).removed_at
    assert OperationLog.exists?(operation_type: "drive_item.tags_updated", organization: @organization)
  end

  test "自動で付いたタグを利用者が付け直すと手動の付与になる" do
    attach(@tag, @file, source: "automatic")
    update_tags([ @file.id ], add: [ @tag.id ])
    assert_equal "manual", DriveItemTag.find_by!(drive_item_id: @file.id, tag_id: @tag.id).source
  end

  test "使えない対象が1つでもあれば、どのファイルも変えない" do
    foreign_file = drive_items(:two)
    [ [ [ @file.id, foreign_file.id ], [ @tag.id ] ], [ [ @file.id, drive_items(:one).id ], [ @tag.id ] ],
      [ [ @file.id, drive_items(:deleted_report).id ], [ @tag.id ] ], [ [ @file.id ], [ @tag.id, @foreign_tag.id ] ] ].each do |items, tags|
      update_tags(items, add: tags)
      assert_response :not_found
    end
    [ [ [], [ @tag.id ], [] ], [ [ @file.id ], [], [] ], [ [ @file.id.to_s ], [ @tag.id ], [] ], [ [ @file.id ], [ @tag.id ], [ @tag.id ] ],
      [ (1..501).to_a, [ @tag.id ], [] ] ].each do |items, add, remove|
      update_tags(items, add: add, remove: remove)
      assert_response :unprocessable_content
    end
    assert_equal 0, DriveItemTag.count
  end

  test "一覧と詳細は付いているタグを返し、外したタグは返さない" do
    attach(@tag, @file, source: "automatic")
    attach(@other, @file, removed_at: Time.current)
    expected = [ { "id" => @tag.id, "name" => "JR京都線", "source" => "automatic" } ]
    get "#{@base}/drive_items", params: { parent_id: @file.parent_id }
    assert_equal expected, response.parsed_body.find { |item| item["id"] == @file.id }.fetch("tags")
    get "#{@base}/drive_items/#{@file.id}"
    assert_equal expected, response.parsed_body.fetch("tags")
  end

  test "一覧のタグの読み込みは、ファイルの数だけ問い合わせを増やさない" do
    queries = lambda do
      count = 0
      callback = ->(*, payload) { count += 1 if payload[:sql].match?(/"(drive_item_)?tags"/) }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { get "#{@base}/drive_items", params: { parent_id: @file.parent_id } }
      count
    end
    attach(@tag, @file)
    before = queries.call
    3.times { |index| attach(@tag, create_file("追加#{index}")) }
    assert_equal before, queries.call
  end

  test "タグ ID の検索は完全一致で、名前の検索は部分一致になる" do
    similar = @organization.tags.create!(name: "JR京都線（普通）")
    second = create_file("二つ目", parent: nil)
    attach(@tag, @file)
    attach(similar, @file)
    attach(similar, second)

    assert_equal [ @file.id ], search(tag_id: @tag.id, q: "無視される検索語", scope: "organization")
    # 2つのタグに一致するファイルも1件になる。
    assert_equal [ @file.id, second.id ].sort, search(q: "ｊｒ京都", scope: "organization").sort
    assert_equal 2, response.parsed_body.dig("meta", "total_count")
    assert_equal [ second.id ], search(q: "京都線")
    assert_equal [ @file.id ], search(q: "京都線", scope: "current", parent_id: @file.parent_id)
    assert_equal [ @file.id ], search(q: "京都線", scope: "organization", per_page: 1, page: 1) | search(q: "京都線", scope: "organization", per_page: 1, page: 2) - [ second.id ]
    assert_empty search(q: "", scope: "organization")
  end

  test "ゴミ箱のファイル、外したタグ、削除したタグ、別の組織のタグは検索に出ない" do
    attach(@tag, drive_items(:deleted_report))
    attach(@other, @file, removed_at: Time.current)
    attach(@foreign_tag, drive_items(:two), organization: organizations(:two))
    [ @tag.id, @other.id, @foreign_tag.id, "abc", "0" ].each do |id|
      assert_empty search(tag_id: id, scope: "organization"), id.to_s
      assert_response :ok
    end
  end

  test "外部共有のレスポンスにタグを含めない" do
    attach(@tag, @file)
    post "#{@base}/external_shares", params: { external_share: { name: "共有", drive_item_ids: [ @file.id ], expires_in_days: 7 } }, as: :json
    assert_response :created
    token = response.body[%r{share/([A-Za-z0-9_\-]+)}, 1]
    get "/api/v1/public/shares/#{token}"
    assert_response :ok
    assert_not_includes response.body, "JR京都線"
  end

  private

  def update_tags(items, add: [], remove: [])
    post "#{@base}/drive_items/bulk_update_tags", params: { drive_item_ids: items, add_tag_ids: add, remove_tag_ids: remove }, as: :json
  end

  def search(**params)
    get "#{@base}/drive_items/search", params: { target: "tag", **params }
    response.parsed_body.fetch("data").pluck("id")
  end

  def attach(tag, item, source: "manual", removed_at: nil, organization: @organization)
    DriveItemTag.create!(organization: organization, tag: tag, drive_item: item, source: source, removed_at: removed_at)
  end

  def create_file(name, parent: @file.parent)
    @organization.drive_items.create!(name: name, parent: parent, owner_user: @user, item_type: :file, extension: "mp3",
      storage_key: "#{SecureRandom.uuid}.mp3")
  end
end
