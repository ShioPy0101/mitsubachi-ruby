require "test_helper"

class Tags::AssignAutomaticallyTest < ActiveSupport::TestCase
  Selection = Tags::AssignAutomatically::Selection

  setup do
    @organization = organizations(:one)
    @file = drive_items(:child_file)
    @existing = @organization.tags.create!(name: "車内放送")
  end

  test "既存のタグと新しいタグを同時に付け、繰り返しても重ならない" do
    selections = [ Selection.new(@file.id, @existing.id, "車内放送"), Selection.new(@file.id, nil, "京阪本線"), Selection.new(@file.id, nil, "車内放送") ]
    assert_equal 2, assign(selections)
    assert_equal 0, assign(selections)
    assert_equal %w[京阪本線 車内放送], @file.visible_drive_item_tags.map { |assignment| assignment.tag.name }.sort
    assert @file.drive_item_tags.all?(&:automatic?)
  end

  test "手動の付与を自動に変えず、利用者が外したタグを付け直さない" do
    manual = attach(@existing, source: "manual")
    removed = attach(@organization.tags.create!(name: "京阪本線", origin_name: "京阪本線"), source: "automatic", removed_at: Time.current)
    assert_equal 0, assign([ Selection.new(@file.id, @existing.id, ""), Selection.new(@file.id, nil, "京阪本線") ])
    assert manual.reload.manual?
    assert removed.reload.removed_at
  end

  test "管理者が削除したタグは、ID でも名前でも復活しない" do
    tag = @organization.tags.create!(name: "京阪本線", origin_name: "京阪本線", deleted_at: Time.current)
    assert_no_difference("Tag.count") do
      assert_equal 0, assign([ Selection.new(@file.id, tag.id, ""), Selection.new(@file.id, nil, "京阪本線") ])
    end
  end

  test "別の組織のファイルとタグ、フォルダー、ゴミ箱のファイルには付けず、そのための新しいタグも作らない" do
    foreign = organizations(:two).tags.create!(name: "他組織")
    assert_no_difference("Tag.count") do
      assert_equal 0, assign([ Selection.new(drive_items(:two).id, nil, "新しいタグ"), Selection.new(@file.id, foreign.id, ""),
        Selection.new(drive_items(:one).id, @existing.id, ""), Selection.new(drive_items(:deleted_report).id, @existing.id, "") ])
    end
  end

  private

  def assign(selections)
    Tag.transaction { Tags::AssignAutomatically.new(organization: @organization).call(selections) }
  end

  def attach(tag, **attributes)
    DriveItemTag.create!(organization: @organization, drive_item: @file, tag: tag, **attributes)
  end
end
