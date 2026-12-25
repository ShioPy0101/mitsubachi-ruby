require "test_helper"

# ファイルの移動・ゴミ箱・完全削除に、タグの付与がどう従うか。
class TagLifecycleTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:one)
    @organization = organizations(:one)
    @destination = organizations(:two)
    @base = "/api/v1/organizations/#{@organization.id}/drive_items"
    @folder = drive_items(:one)
    @file = drive_items(:child_file)
    @tag = @organization.tags.create!(name: "車内放送")
    @assignment = DriveItemTag.create!(organization: @organization, drive_item: @file, tag: @tag, source: "manual")
    sign_in_with_magic_link(@user)
  end

  test "同じ組織の中の移動・ゴミ箱・復元ではタグを保つ" do
    patch "#{@base}/#{@file.id}/move", params: { parent_id: drive_items(:child_folder).id }, as: :json
    assert_response :ok
    delete "#{@base}/#{@file.id}"
    assert_response :ok
    post "#{@base}/#{@file.id}/restore", as: :json
    assert_response :ok
    assert_equal [ @tag.id ], response.parsed_body.fetch("tags").pluck("id")
  end

  test "別の組織へフォルダーごと移すと、配下のファイルからタグを外す" do
    OrganizationMembership.create!(user: @user, organization: @destination, role: :member, status: :active)
    target = @destination.drive_items.create!(name: "移動先", owner_user: @user, item_type: :directory)
    patch "#{@base}/#{@folder.id}/move", params: { parent_id: target.id, destination_organization_id: @destination.id }, as: :json
    assert_response :ok
    assert_equal @destination.id, @file.reload.organization_id
    assert_not DriveItemTag.exists?(@assignment.id)
    assert @tag.reload.deleted_at.nil?
  end

  test "個別・一括の完全削除で付与を消し、タグは残す" do
    second = @organization.drive_items.create!(name: "二つ目", owner_user: @user, item_type: :file, extension: "mp3",
      storage_key: "#{SecureRandom.uuid}.mp3")
    DriveItemTag.create!(organization: @organization, drive_item: second, tag: @tag, source: "automatic")
    [ @file, second ].each { |item| delete "#{@base}/#{item.id}" }
    delete "#{@base}/#{@file.id}/purge"
    assert_response :ok
    delete "#{@base}/bulk_purge", params: { drive_item_ids: [ second.id ] }, as: :json
    assert_response :ok
    assert second.reload.purged_at
    assert_equal 0, DriveItemTag.where(tag_id: @tag.id).count
    assert Tag.exists?(@tag.id)
  end
end
