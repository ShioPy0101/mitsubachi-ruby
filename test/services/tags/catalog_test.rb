require "test_helper"

class Tags::CatalogTest < ActiveSupport::TestCase
  setup do
    @organization = organizations(:one)
    @catalog = Tags::Catalog.new(organization: @organization)
  end

  test "既存のタグを表記の違いを越えて再利用し、無い名前だけを作る" do
    existing = @organization.tags.create!(name: "JR京都線")
    resolved = nil
    assert_difference("Tag.count", 1) { resolved = @catalog.resolve!([ "ＪＲ京都線", "京阪本線", "京阪本線" ]) }
    assert_equal existing, resolved.fetch("ＪＲ京都線")
    assert_equal "京阪本線", resolved.fetch("京阪本線").name
    assert_no_difference("Tag.count") { @catalog.resolve!([ "京阪本線" ]) }
  end

  test "改名したタグは元の名前の候補でも同じタグになり、作り直さない" do
    tag = @catalog.resolve!([ "JR大阪環状線" ]).values.sole
    tag.update!(name: "環状線")
    assert_no_difference("Tag.count") { assert_equal tag, @catalog.resolve!([ "JR大阪環状線" ]).values.sole }
  end

  test "削除したタグは候補に挙がっても作り直さない" do
    tag = @catalog.resolve!([ "京阪本線" ]).values.sole
    tag.update!(name: "京阪", deleted_at: Time.current)
    assert_no_difference("Tag.count") { assert_empty @catalog.resolve!([ "京阪本線", "京阪" ]) }
  end

  test "タグ名に使えない候補は無視し、別の組織のタグは使わない" do
    foreign = organizations(:two).tags.create!(name: "京阪本線")
    resolved = @catalog.resolve!([ "", "a" * 101, "京阪本線" ])
    assert_equal [ "京阪本線" ], resolved.keys
    assert_not_equal foreign, resolved.values.sole
  end
end

# 並行する接続の間で一意制約が働くことを確かめるため、テスト全体を包むトランザクションを使わない。
class Tags::CatalogConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup do
    @organization = Organization.create!(name: "並行処理")
  end

  teardown do
    Tag.where(organization_id: @organization.id).delete_all
    @organization.destroy!
  end

  test "並行する処理が同じ候補を違う順で作っても、タグは1つずつになる" do
    ready = Queue.new
    start = Queue.new
    names = %w[京阪本線 京阪宇治線 車内放送]
    threads = [ names, names.reverse, names.rotate ].map do |order|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          start.pop
          Tag.transaction do
            resolved = Tags::Catalog.new(organization: @organization).resolve!(order)
            sleep 0.05
            resolved.transform_values(&:id)
          end
        end
      end
    end
    threads.size.times { ready.pop }
    threads.size.times { start << true }

    results = threads.map(&:value)
    assert_equal 1, results.uniq.size
    assert_equal names.sort, Tag.where(organization_id: @organization.id).pluck(:name).sort
  end
end
