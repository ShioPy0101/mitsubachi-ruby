require "test_helper"

class TagTest < ActiveSupport::TestCase
  setup { @organization = organizations(:one) }

  test "表記の幅・大文字小文字・空白だけが違う名前は同じ組織に重ねて作れない" do
    @organization.tags.create!(name: "JR 京都線")
    assert_raises(ActiveRecord::RecordNotUnique) do
      Tag.transaction(requires_new: true) { @organization.tags.create!(name: " ｊｒ　京都線 ") }
    end
    assert_nothing_raised { organizations(:two).tags.create!(name: "JR 京都線") }
  end

  test "空・長すぎる・制御文字を含む名前は使えない" do
    [ "", "　", "あ" * 101, "駅\u0000名", "駅\u200b名" ].each do |name|
      assert_not @organization.tags.new(name: name).valid?, name.inspect
    end
  end

  test "ファイルと違う組織のタグは、検証を通らない経路でも DB が拒否する" do
    foreign = organizations(:two).tags.create!(name: "他組織")
    file = drive_items(:child_file)
    [ @organization, organizations(:two) ].each do |organization|
      assert_raises(ActiveRecord::InvalidForeignKey) do
        DriveItemTag.transaction(requires_new: true) do
          DriveItemTag.insert!({ organization_id: organization.id, drive_item_id: file.id, tag_id: foreign.id, source: "manual" })
        end
      end
    end
  end
end
