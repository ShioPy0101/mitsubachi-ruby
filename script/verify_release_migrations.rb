# frozen_string_literal: true

# 実行: bin/rails runner -e test script/verify_release_migrations.rb
require "etc"
require "fileutils"
require "json"
require "open3"
require "pg"
require "securerandom"
require "tmpdir"
require_relative "release_migrations/fixtures"

module ReleaseMigrationVerification
  PATHS = {
    main: "origin/main",
    system: "origin/refactor/release-system-admin",
    split: "origin/feat/release-ruby-audio-split",
    gateway: "origin/feat/release-ruby-gateway-settings",
    analysis: "origin/feat/release-ruby-audio-analysis",
    collection: "origin/feat/release-ruby-collection-review",
    release: "origin/release",
    head: "HEAD"
  }.freeze
  SOCKET = "/var/run/postgresql"
  CLI_ENV = {
    "PATH" => ENV.fetch("PATH"), "PGHOST" => SOCKET, "PGPORT" => "5432",
    "PGUSER" => Etc.getpwuid.name, "PGOPTIONS" => "-c lock_timeout=5s -c statement_timeout=120s"
  }.freeze

  def self.assert!(condition, message)
    raise message unless condition
  end

  def self.run!(*args)
    output, error, status = Open3.capture3(CLI_ENV, *args, unsetenv_others: true)
    raise "#{args.first} failed: #{error}" unless status.success?

    output
  end

  def self.git(*args)
    run!("git", *args)
  end

  def self.pg(name, &block)
    PG.connect(host: SOCKET, port: 5432, dbname: name, user: Etc.getpwuid.name,
      options: CLI_ENV.fetch("PGOPTIONS"), &block)
  end

  def self.create(admin, prefix, suffix)
    name = "#{prefix}_#{suffix}"
    admin.exec("CREATE DATABASE #{admin.quote_ident(name)}")
    name
  end

  def self.migrate(database, label, paths, root, shas)
    directory = root.join(label)
    directory.mkpath
    sha = shas.fetch(paths)
    files = git("ls-tree", "-r", "--name-only", sha, "db/migrate").lines.map(&:strip)
    files.each { |file| directory.join(File.basename(file)).write(git("show", "#{sha}:#{file}")) }
    ActiveRecord::Base.establish_connection(adapter: "postgresql", host: SOCKET, port: 5432,
      username: Etc.getpwuid.name, database: database, variables: { lock_timeout: "5s", statement_timeout: "120s" })
    pool = ActiveRecord::Base.connection_pool
    context = ActiveRecord::MigrationContext.new([ directory.to_s ], pool.schema_migration, pool.internal_metadata)
    already = context.get_all_versions
    assert!((already - context.migrations.map(&:version)).empty?, "#{label} omits applied versions")
    $stdout.flush
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    ActiveRecord::Migration.suppress_messages { context.migrate }
    versions = context.get_all_versions - already
    puts "#{label} #{sha[0, 12]} #{format('%.3fs', Process.clock_gettime(Process::CLOCK_MONOTONIC) - elapsed)} #{versions.join(', ')}"
  ensure
    ActiveRecord::Base.connection_pool.disconnect!
  end

  def self.snapshot(name)
    pg(name) do |db|
      tables = db.exec(<<~SQL).column_values(0)
        SELECT tablename FROM pg_tables WHERE schemaname = 'public'
          AND tablename NOT IN ('schema_migrations', 'ar_internal_metadata') ORDER BY tablename
      SQL
      tables.to_h do |table|
        rows = db.exec("SELECT to_jsonb(row)::text FROM #{db.quote_ident(table)} AS row ORDER BY to_jsonb(row)::text")
                 .column_values(0).map { |row| JSON.parse(row) }
        [ table, rows ]
      end
    end
  end

  def self.verify_preserved(before, after, label)
    before.each do |table, rows|
      following = after.fetch(table)
      assert!(rows.size == following.size, "#{label} #{table}: count changed")
      # 既存列を主キーを含む行単位で比較する。追加列だけを対象外にする。
      next if rows.empty?

      columns = rows.first.keys
      projected = following.map { |row| row.slice(*columns) }.sort_by { |row| JSON.generate(row) }
      assert!(rows.sort_by { |row| JSON.generate(row) } == projected, "#{label} #{table}: existing values changed")
    end
  end

  def self.verify_integrity(name)
    pg(name) do |db|
      invalid = db.exec("SELECT conname FROM pg_constraint WHERE connamespace = 'public'::regnamespace AND NOT convalidated").ntuples
      bad_indexes = db.exec("SELECT indexrelid FROM pg_index JOIN pg_class ON pg_class.oid = indexrelid WHERE relnamespace = 'public'::regnamespace AND NOT indisvalid").ntuples
      assert!(invalid.zero? && bad_indexes.zero?, "#{name}: unvalidated constraints or indexes")
      duplicate_members = db.exec("SELECT organization_id, user_id FROM organization_memberships GROUP BY 1, 2 HAVING count(*) > 1").ntuples
      assert!(duplicate_members.zero?, "#{name}: duplicated membership")
      mismatched_parents = db.exec("SELECT item.id FROM drive_items item LEFT JOIN drive_items parent ON parent.id = item.parent_id WHERE item.parent_id IS NOT NULL AND (parent.id IS NULL OR parent.organization_id <> item.organization_id OR parent.item_type <> 1)").ntuples
      assert!(mismatched_parents.zero?, "#{name}: orphaned or cross-organization file")
      missing_log_targets = db.exec("SELECT log.id FROM operation_logs log LEFT JOIN drive_items item ON log.target_id = item.id WHERE log.target_type = 'DriveItem' AND (item.id IS NULL OR item.organization_id <> log.organization_id)").ntuples
      assert!(missing_log_targets.zero?, "#{name}: invalid audit target")
      mismatches = db.exec(<<~SQL).ntuples
        SELECT users.id FROM users JOIN organization_memberships membership
          ON membership.user_id = users.id AND membership.organization_id = users.organization_id
        WHERE users.role = 1 AND membership.role <> 1
      SQL
      assert!(mismatches == 1, "#{name}: expected preserved legacy role mismatch")
    end
  end

  def self.schema(name)
    sql = run!("pg_dump", "--schema-only", "--no-owner", "--no-acl", name)
      .lines.reject { |line| line.start_with?("\\restrict ", "\\unrestrict ") }.join
    # PostgreSQL はダンプ復元時に文字列配列の text キャストを要素ごとに展開する。
    sql.gsub(/\(\(ARRAY\[([^\]]+)\]\)::text\[\]\)/) do
      items = Regexp.last_match(1)
      "(ARRAY[#{items.gsub(/'[^']+'::character varying/) { |item| "(#{item})::text" }}])"
    end
  end

  def self.verify_interrupted!(database, root, shas, before)
    # 2本目の CREATE TABLE を意図的に競合させ、直前の DDL と適用履歴を確認する。
    pg(database) { |db| db.exec("CREATE TABLE ai_audio_segments (id bigint PRIMARY KEY)") }
    begin
      migrate(database, "interrupted_release", :release, root, shas)
      raise "Expected second migration to fail"
    rescue StandardError => error
      assert!(error.full_message.include?("PG::DuplicateTable"), "Unexpected migration failure: #{error.message}")
    end
    pg(database) do |db|
      versions = db.exec("SELECT version FROM schema_migrations WHERE version LIKE '202612%' ORDER BY version").column_values(0)
      assert!(versions == [ "20261206001500" ], "Interrupted migration marked an incomplete version as applied")
      rolled_back = db.exec("SELECT to_regclass('public.ai_audio_jobs') IS NULL").getvalue(0, 0)
      assert!(rolled_back == "t", "Interrupted migration left a partially created jobs table")
    end
    verify_preserved(before, snapshot(database), "interrupted release")
    puts "Interrupted migration verified: previously committed version preserved, failed version rolled back."
  end

  def self.verify!(root, admin)
    prefix = "mit_migration_#{SecureRandom.hex(4)}"
    shas = PATHS.transform_values { |ref| git("rev-parse", "--verify", "#{ref}^{commit}").strip }
    puts "Synthetic data. Local PostgreSQL only. Scratch databases: #{prefix}_*"
    shas.each { |key, sha| puts "#{key}=#{sha}" }
    name = create(admin, prefix, "main")
    migrate(name, "main", :main, root, shas)
    pg(name) { |db| ReleaseMigrationFixtures.seed_main(db) }
    before = snapshot(name)
    verify_integrity(name)
    backup = root.join("main.dump").to_s
    run!("pg_dump", "--format=custom", "--no-owner", "--no-acl", "--file", backup, name)

    restore = ->(suffix) do
      db = create(admin, prefix, suffix)
      run!("pg_restore", "--exit-on-error", "--no-owner", "--no-acl", "--dbname", db, backup)
      assert!(snapshot(db) == before && schema(db) == schema(name), "#{suffix}: main backup restore mismatch")
      db
    end
    recovery = restore.call("recovery")
    puts "Verified main backup restore (#{recovery})"
    verify_interrupted!(restore.call("interrupted"), root, shas, before)

    release = restore.call("via_release")
    migrate(release, "release", :release, root, shas)
    verify_preserved(before, snapshot(release), "main → release")
    migrate(release, "head_after_release", :head, root, shas)
    direct = restore.call("direct")
    migrate(direct, "head_direct", :head, root, shas)
    fresh = create(admin, prefix, "fresh")
    migrate(fresh, "head_fresh", :head, root, shas)
    staged = restore.call("staged")
    previous = before
    %i[system split gateway analysis collection release head].each do |step|
      migrate(staged, "staged_#{step}", step, root, shas)
      verify_preserved(previous, snapshot(staged), "staged #{step}")
      if step == :split
        pg(staged) { |db| ReleaseMigrationFixtures.seed_split(db) }
      elsif step == :analysis
        pg(staged) { |db| ReleaseMigrationFixtures.seed_analysis(db) }
      end
      previous = snapshot(staged)
    end

    [ release, direct, staged ].each do |database|
      verify_preserved(before, snapshot(database), database)
      verify_integrity(database)
      pg(database) do |db|
        assert!(db.exec("SELECT count(*) FROM organizations WHERE audio_only_uploads IS DISTINCT FROM false").getvalue(0, 0) == "0",
          "#{database}: unexpected default upload policy")
      end
    end
    assert!(snapshot(release) == snapshot(direct), "direct and release data differ")
    assert!([ direct, fresh, staged ].all? { |database| schema(database) == schema(release) }, "final PostgreSQL schema differs by route")

    puts "Original rows and values verified: #{before.select { |_, rows| rows.any? }.transform_values(&:size)}"
    puts "Staged AI rows and values verified: #{previous.select { |table, rows| table.start_with?('ai_') && rows.any? }.transform_values(&:size)}"
    puts "One intentional legacy user role disagreement preserved; audio_only_uploads=false added to existing organizations."
    verify_application!(staged, root)
    verify_legacy_application!(release, root, shas.fetch(:main))
  end

  def self.verify_application!(database, root)
    ActiveRecord::Base.establish_connection(adapter: "postgresql", host: SOCKET, port: 5432,
      username: Etc.getpwuid.name, database: database)
    require "action_dispatch/testing/integration"
    require_relative "release_migrations/application_probe"
    ReleaseMigrationApplicationProbe.verify!(root.join("storage"))
  ensure
    ActiveRecord::Base.connection_pool.disconnect!
  end

  def self.verify_legacy_application!(database, root, sha)
    archive = root.join("main-source.tar").to_s
    git("archive", "--output=#{archive}", sha)
    main = root.join("main_app")
    main.mkpath
    run!("tar", "-xf", archive, "-C", main.to_s)
    env = { "BUNDLE_GEMFILE" => nil, "DATABASE_URL" => "postgresql:///#{database}?host=%2Fvar%2Frun%2Fpostgresql",
      "RAILS_ENV" => "test", "FILE_STORAGE_ROOT" => root.join("storage").to_s }
    probes = main.join("script/release_migrations")
    probes.mkpath
    %w[application_probe.rb fixtures.rb].each do |file|
      FileUtils.cp(Rails.root.join("script/release_migrations", file), probes)
    end
    probes.join("legacy_probe.rb").write(<<~RUBY)
      require_relative "application_probe"
      ReleaseMigrationApplicationProbe.verify_legacy!
    RUBY
    Bundler.with_unbundled_env do
      output, error, status = Open3.capture3(env, "bin/rails", "runner", "-e", "test",
        "script/release_migrations/legacy_probe.rb", chdir: main.to_s)
      raise "Main app compatibility failed: #{output}#{error}" unless status.success?
      puts output
    end
  end
end

abort "Run with Rails test. This script only creates isolated local verification databases." unless Rails.env.test?
Dir.mktmpdir("mitsubachi-release-migrations-") do |root|
  ReleaseMigrationVerification.pg("postgres") do |admin|
    ReleaseMigrationVerification.verify!(Pathname(root), admin)
  end
end
