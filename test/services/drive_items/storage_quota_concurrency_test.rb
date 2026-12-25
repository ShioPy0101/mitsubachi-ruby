require "test_helper"

module DriveItems
  # 同時の保存は別々の接続で起きるので、テストの共有トランザクションの外で確かめる。
  class StorageQuotaConcurrencyTest < ActiveSupport::TestCase
    self.use_transactional_tests = false

    setup do
      suffix = SecureRandom.hex(4)
      @policy = AiUsagePolicy.create!(name: "storage-#{suffix}", ai_enabled: false, transcription_method: "none", cloud_correction: false, storage_limit_bytes: 10)
      @organization = Organization.create!(name: "storage-#{suffix}", ai_usage_policy: @policy)
      @user = User.create!(email: "storage-#{suffix}@example.com", password: SecureRandom.hex(16))
    end

    teardown do
      DriveItem.where(organization: @organization).delete_all
      Organization.where(id: @organization.id).delete_all
      User.where(id: @user.id).delete_all
      AiUsagePolicy.where(id: @policy.id).delete_all
    end

    test "同時に保存しても上限を超えない" do
      gate = Queue.new
      threads = Array.new(3) do |index|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            gate.pop
            organization = Organization.find(@organization.id)
            DriveItem.transaction do
              StorageQuota.new(organization).reserve!(6)
              organization.drive_items.create!(name: "file-#{index}", owner_user_id: @user.id, item_type: :file, extension: "txt",
                storage_key: "#{SecureRandom.uuid}.txt", file_size: 6)
              sleep 0.02
            end
            :saved
          rescue StorageQuota::Exceeded
            :refused
          end
        end
      end
      threads.size.times { gate << true }
      assert_equal({ saved: 1, refused: 2 }, threads.map(&:value).tally)
      assert_equal 6, StorageQuota.new(@organization).used_bytes
    end
  end
end
