# frozen_string_literal: true

require "action_dispatch/testing/integration"
require_relative "fixtures"

module ReleaseMigrationApplicationProbe
  def self.check!(state, message)
    raise message unless state
  end

  def self.session(email)
    session = ActionDispatch::Integration::Session.new(Rails.application)
    token = SecureRandom.hex(24)
    EmailAuthentication.create!(email: "#{email}@migration.example.test", token: Digest::SHA256.hexdigest(token),
      purpose: "login", expires_at: 10.minutes.from_now)
    session.post("/api/v1/auth/verify", params: { token: token }, as: :json)
    session
  end

  def self.get(session, path, status: 200)
    session.get(path, as: :json)
    check!(session.response.status == status, "#{path.gsub(ReleaseMigrationFixtures::SHARE_TOKEN, '[share]')}: expected #{status}, got #{session.response.status}")
    session.response.parsed_body if session.response.media_type == "application/json"
  end

  def self.verify!(storage)
    Rails.configuration.x.file_storage_root = storage.to_s
    folder = storage.join("drive_items")
    folder.mkpath
    ReleaseMigrationFixtures::FILES.each { |key, content| folder.join(key).binwrite(content) }
    member = session("member")
    check!(member.response.ok?, "existing member could not verify login")
    list = get(member, "/api/v1/organizations/1/drive_items?parent_id=1")
    check!(list.pluck("id").include?(2), "existing file missing from its folder")
    get(member, "/api/v1/organizations/1/drive_items/2/download")
    check!(member.response.headers["X-Accel-Redirect"].to_s.end_with?("/main-verification-source.txt"), "invalid file delivery reference")
    get(member, "/api/v1/organizations/2/drive_items", status: 404)
    check!(DriveItem.find(2).absolute_storage_path.binread == ReleaseMigrationFixtures::FILES.fetch("main-verification-source.txt"), "file payload differs")

    share = ActionDispatch::Integration::Session.new(Rails.application)
    get(share, "/api/v1/public/shares/#{ReleaseMigrationFixtures::SHARE_TOKEN}")
    get(share, "/api/v1/public/shares/#{ReleaseMigrationFixtures::SHARE_TOKEN}/items/2/download")

    mixed = session("mixed")
    check!(mixed.response.ok?, "multi-organization account could not verify login")
    get(mixed, "/api/v1/organizations/1/drive_items")
    get(mixed, "/api/v1/organizations/2/drive_items")
    get(mixed, "/api/v1/organization_management/organizations/1", status: 404)
    get(mixed, "/api/v1/organization_management/organizations/2/members")

    admin = session("unaffiliated")
    check!(admin.response.ok?, "unaffiliated administrator could not verify login")
    get(admin, "/api/v1/admin/dashboard")
    get(admin, "/api/v1/organization_management/organizations/1/operation_logs")
    get(admin, "/api/v1/organization_management/organizations/1/drive_item_access_logs")
    check!(session("account-suspended").response.status == 401, "suspended account could log in")
    check!(session("membership-suspended").response.status == 403, "suspended membership could log in")

    permissions = get(member, "/api/v1/organizations/1/audio_preferences")
    check!(permissions.dig("data", "ai_materials", "upload"), "migrated AI permissions are ineffective")
    job = get(member, "/api/v1/organizations/1/ai_audio_jobs/1")
    check!(job.dig("data", "state") == "completed", "existing AI job state changed")
    check!(AiAudioAnalysis.find(1).transcription == "Existing transcription", "existing transcript changed")
    puts "Migrated application verified: login, tenant switch, folder/file delivery, public share, audits, suspension and existing AI job."
  end

  def self.verify_legacy!
    member = session("member")
    check!(member.response.ok?, "main app could not log in against the updated schema")
    get(member, "/api/v1/organizations/1/drive_items?parent_id=1")
    get(member, "/api/v1/organizations/1/drive_items/2/download")
    share = ActionDispatch::Integration::Session.new(Rails.application)
    get(share, "/api/v1/public/shares/#{ReleaseMigrationFixtures::SHARE_TOKEN}")
    puts "Main application login, Drive listing, file delivery and public share verified against the updated schema."
  end
end
