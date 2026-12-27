require "test_helper"

class AiMaterialsProviderAnswerFileTest < ActiveSupport::TestCase
  FILES = AiMaterials::ProviderAnswerFile

  setup do
    @previous = Rails.configuration.x.file_storage_root
    @root = Dir.mktmpdir
    Rails.configuration.x.file_storage_root = @root
  end

  teardown do
    Rails.configuration.x.file_storage_root = @previous
    FileUtils.remove_entry(@root)
  end

  test "応答をそのまま保存し、内容が変わっていれば返さない" do
    saved = FILES.store(pack("{\"text\":\"東京\"}"))
    assert_equal "{\"text\":\"東京\"}", FILES.read(saved)
    assert_equal 0o640, FILES.path(saved["storage_key"]).stat.mode & 0o777
    File.binwrite(FILES.path(saved["storage_key"]), ActiveSupport::Gzip.compress("{}"))
    assert_nil FILES.read(saved)
  end

  test "保存できない応答は、理由だけを残して例外にしない" do
    assert_nil FILES.store(nil)
    [ 1, "not base64!", [ "not gzip" ].pack("m0"), pack("x" * (FILES::MAX_BYTES + 1)) ].each do |value|
      assert_equal({ "omitted" => "store_failed" }, FILES.store(value))
    end
    assert_empty Dir.glob("#{@root}/**/*").select { File.file?(it) }
  end

  test "保存先の外を指すキーを読まず、消さない" do
    outside = File.join(@root, "secret.json.gz")
    File.write(outside, "x")
    [ "../secret.json.gz", "/etc/passwd", "20261228/../../secret.json.gz" ].each do |key|
      assert_nil FILES.read({ "storage_key" => key })
      assert_raises(FILES::Invalid) { FILES.discard({ "storage_key" => key }) }
    end
    assert_path_exists outside
  end

  private

  def pack(body) = [ ActiveSupport::Gzip.compress(body) ].pack("m0")
end
