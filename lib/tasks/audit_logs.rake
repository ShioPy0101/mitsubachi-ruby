namespace :audit_logs do
  desc "操作履歴の自己参照ログ件数を表示する"
  task count_self_reads: :environment do
    count = OperationLogs::SelfReadMaintenance.new.count
    puts "audit_log.index/show: #{count}件"
  end

  desc "操作履歴の自己参照ログを削除する（DRY_RUN=falseで実削除）"
  task purge_self_reads: :environment do
    dry_run = ENV.fetch("DRY_RUN", "true") != "false"
    count = OperationLogs::SelfReadMaintenance.new.purge!(dry_run: dry_run)
    status = dry_run ? "dry-run" : "deleted"
    puts "audit_log.index/show: #{count}件 (#{status})"
  end

  desc "操作履歴から判定できる過去のアクセスにsystem_adminの印を付ける（DRY_RUN=falseで実更新）"
  task backfill_access_actor_roles: :environment do
    dry_run = ENV.fetch("DRY_RUN", "true") != "false"
    result = DriveItemAccessLogs::ActorRoleBackfill.new.call(dry_run: dry_run)
    status = dry_run ? "dry-run" : "updated"
    puts "system_admin: #{result.fetch(:system_admin)}件, 不明: #{result.fetch(:unknown)}件 (#{status})"
  end
end
