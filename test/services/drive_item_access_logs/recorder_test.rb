require "test_helper"

class DriveItemAccessLogs::RecorderTest < ActiveSupport::TestCase
  setup do
    @organization = organizations(:one)
    @user = users(:one)
    @drive_item = drive_items(:child_file)
    @request = Struct.new(:remote_ip, :user_agent, :request_id).new("203.0.113.10", "RecorderTest/1.0", "req-service")
  end

  test "5分以内の stream ログは重複作成しない" do
    assert_difference "DriveItemAccessLog.count", 1 do
      build_recorder("stream").call
    end

    assert_no_difference "DriveItemAccessLog.count" do
      build_recorder("stream").call
    end
  end

  test "5分を超えると stream ログを再作成する" do
    build_recorder("stream").call
    DriveItemAccessLog.order(:id).last.update_column(:occurred_at, 6.minutes.ago)

    assert_difference "DriveItemAccessLog.count", 1 do
      build_recorder("stream").call
    end
  end

  test "すべてのアクセス種別でアクセス時点の権限を保存し、後の権限変更で書き換えない" do
    @user.update!(role: :system_admin)
    DriveItemAccessLog::ACTIONS.each { |action| assert build_recorder(action).call.success? }
    logs = DriveItemAccessLog.last(DriveItemAccessLog::ACTIONS.size)
    assert_equal DriveItemAccessLog::ACTIONS.sort, logs.map(&:action).sort

    @user.update!(role: :member)
    assert logs.all? { |log| log.reload.actor_system_admin }

    build_recorder("preview").call
    assert_equal false, DriveItemAccessLog.order(:id).last.actor_system_admin
  end

  test "stream の重複抑止は権限変更の前後をまとめない" do
    @user.update!(role: :system_admin)
    build_recorder("stream").call
    @user.update!(role: :member)

    assert_difference "DriveItemAccessLog.where(action: 'stream', actor_system_admin: false).count", 1 do
      2.times { build_recorder("stream").call }
    end
  end

  test "一括記録もアクセス時点の権限を保存し、利用者のいないアクセスは system_admin として扱わない" do
    @user.update!(role: :system_admin)
    [ [ @user, true ], [ nil, false ] ].each do |user, expected|
      assert DriveItemAccessLogs::BulkRecorder.new(
        organization: @organization, drive_items: [ @drive_item ], action: :bulk_download, request: @request, user: user
      ).call.success?
      assert_equal expected, DriveItemAccessLog.order(:id).last.actor_system_admin
    end
  end

  test "一括記録の保存に失敗したら失敗を返す" do
    result = with_failing_bulk_access_log do
      DriveItemAccessLogs::BulkRecorder.new(
        organization: @organization, drive_items: [ @drive_item ], action: :bulk_download, request: @request, user: @user
      ).call
    end

    assert_not result.success?
    assert_equal "ファイルアクセス履歴の保存に失敗しました", result.error_message
  end

  private

  def build_recorder(action)
    DriveItemAccessLogs::Recorder.new(
      organization: @organization,
      user: @user,
      drive_item: @drive_item,
      action: action,
      request: @request
    )
  end
end
