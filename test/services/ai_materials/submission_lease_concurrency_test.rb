require "test_helper"
require "test_helpers/lock_race_helper"

module AiMaterials
  # 複数の Worker が同時に計画・貸し出し・組み直しを行う場合を、実際の接続を分けて確かめる。
  class SubmissionLeaseConcurrencyTest < ActiveSupport::TestCase
    include LockRaceHelper

    self.use_transactional_tests = false

    RECORDINGS_PER_REQUEST = 3
    WAV = ("RIFF" + [ 36 ].pack("V") + "WAVEfmt " + [ 16, 1, 1, 8000, 16000, 2, 16 ].pack("VvvVVvv") + "data" + [ 0 ].pack("V")).b.freeze

    setup do
      suffix = SecureRandom.hex(4)
      @policy = AiUsagePolicy.create!(name: "lease-#{suffix}", ai_enabled: true, transcription_method: "gemini", cloud_correction: false,
        batch_processing_enabled: true)
      @organization = Organization.create!(name: "lease-#{suffix}", ai_usage_policy: @policy)
      @user = User.create!(email: "lease-#{suffix}@example.com", password: SecureRandom.hex(16))
      @membership = @organization.organization_memberships.create!(user: @user, role: :member, status: :active)
      @submission = AiAudioSubmission.create!(organization: @organization, organization_membership: @membership, submission_id: SecureRandom.uuid,
        processing_mode: "batch", started_at: Time.current, request_max_audio_ms: 3_599_000, request_max_recordings: 20, preparation_timeout_ms: 3_600_000)
      @paths = []
    end

    teardown do
      jobs = AiAudioJob.where(organization: @organization)
      segments = AiAudioSegment.where(ai_audio_job_id: jobs.select(:id))
      AiAudioTranscriptionBatch.where(ai_audio_job_id: jobs.select(:id)).delete_all
      AiAudioAnalysis.where(ai_audio_segment_id: segments.select(:id)).delete_all
      segments.delete_all
      AiAuditEvent.where(organization: @organization).delete_all
      jobs.delete_all
      AiAudioSubmission.where(organization: @organization).delete_all
      DriveItem.where(organization: @organization).delete_all
      @membership.delete
      @user.delete
      @organization.delete
      @policy.delete
      @paths.each { |path| FileUtils.rm_f(path) }
    end

    test "ほかの接続が組の1つのバッチをロックしている間は、残りだけを貸し出さない" do
      ids = create_request!(1)
      leased = nil
      AiAudioTranscriptionBatch.transaction do
        AiAudioTranscriptionBatch.lock.find(ids.second)
        leased = on_other_connection { BatchTranscription.new.lease_groups(limit: 10) }.value
      end
      assert_equal [], leased
      assert_equal ids, BatchTranscription.new.lease_groups(limit: 10).pluck(:id)
    end

    test "同じ submission を扱う Worker がいる間は待たずに戻り、続きは組のまま受け取る" do
      requests = { 1 => create_request!(1), 2 => create_request!(2) }
      first = second = nil
      AiAudioTranscriptionBatch.transaction do
        first = BatchTranscription.new.lease_groups(limit: 1)
        second = on_other_connection { BatchTranscription.new.lease_groups(limit: 10) }.value
      end
      assert_equal requests[1], first.pluck(:id)
      assert_equal [], second
      assert_equal requests[2], BatchTranscription.new.lease_groups(limit: 10).pluck(:id)
    end

    test "複数の Worker が競っても、どの組も1つの Worker が全部を1回だけ受け取る" do
      requests = (1..6).to_h { |group| [ group, create_request!(group) ] }
      total = requests.values.sum(&:size)
      leased = Concurrent::AtomicFixnum.new
      deadline = 20.seconds.from_now
      workers = Array.new(3) do
        on_other_connection do
          calls = []
          while leased.value < total && Time.current < deadline
            batches = BatchTranscription.new.lease_groups(limit: 1)
            next if batches.empty?

            leased.increment(batches.size)
            calls << batches.map { |batch| batch.values_at(:dispatch_group, :id) }
          end
          calls
        end
      end
      calls = workers.flat_map(&:value)
      assert_equal requests.map { |group, ids| ids.map { |id| [ group, id ] } }, calls.sort_by { |call| call.first.first }
    end

    test "組の結果を1つずつ保存している途中では、戻った分だけを貸し出さない" do
      ids = create_request!(1)
      queue = BatchTranscription.new
      leased = queue.lease_groups(limit: 1)
      release = ->(batch) { { "id" => batch[:id], "lease_token" => batch[:lease_token], "outcome" => "released" } }
      queue.report_all([ release.(leased.first) ])
      assert_equal [], on_other_connection { BatchTranscription.new.lease_groups(limit: 10) }.value
      queue.report_all(leased.drop(1).map(&release))
      assert_equal ids, on_other_connection { BatchTranscription.new.lease_groups(limit: 10) }.value.pluck(:id)
    end

    test "別々の録音を同時に組み直しても、組の番号は重ならない" do
      create_request!(1, recordings: 1)
      create_request!(2, recordings: 1)
      leased = BatchTranscription.new.lease_groups(limit: 10)
      results = race_behind(-> { SubmissionPlan.lock!(@submission) }, *leased.map { |batch| -> { split!(batch) } })
      assert_empty results.grep(Exception)
      assert_equal [ 1, 2, 3, 4 ], batches.order(:dispatch_group).pluck(:dispatch_group)
    end

    test "遅れた録音の計画と組み直しが重なっても、番号が重ならず待ち合わない" do
      create_request!(1, recordings: 1)
      leased = BatchTranscription.new.lease_groups(limit: 1).sole
      late = create_job!
      claimed = SubmissionPlan.new.claim
      batch = claimed.fetch(:recordings).sole.fetch(:batches).sole
      plan = { "job_id" => late.id, "duration_ms" => batch[:duration_ms], "parts" => batch[:parts] }
      save = -> { SubmissionPlan.new.save(@submission.id, { "batch_ids" => [ batch[:id] ], "groups" => [ [ plan ] ] }) }
      results = race_behind(-> { SubmissionPlan.lock!(@submission) }, save, -> { split!(leased) })
      assert_empty results.grep(Exception)
      assert_equal [ 1, 2, 3 ], batches.order(:dispatch_group).pluck(:dispatch_group)
    end

    test "まだ計画の無い録音を2つの Worker が同時に計画しても、保存するのは1つだけ" do
      job = create_job!
      batch = batches.sole
      payload = { "batch_ids" => [ batch.id ], "groups" => [ [ { "job_id" => job.id, "duration_ms" => batch.duration_ms, "parts" => batch.parts } ] ] }
      save = -> { SubmissionPlan.new.save(@submission.id, payload) }
      results = race_behind(-> { SubmissionPlan.lock!(@submission) }, save, save)
      assert_equal [ BatchTranscription::Unavailable ], results.grep(Exception).map(&:class)
      assert_equal [ 1 ], batches.pluck(:dispatch_group)
    end

    private

    def batches
      SubmissionPlan.batches_of(@submission)
    end

    # 計画の決まった要求を1つ作り、送る順のバッチの id を返す。
    def create_request!(group, recordings: RECORDINGS_PER_REQUEST)
      jobs = Array.new(recordings) { create_job! }
      AiAudioTranscriptionBatch.where(ai_audio_job: jobs).update_all(dispatch_group: group)
      jobs.map { |job| job.ai_audio_transcription_batches.sole.id }
    end

    LENGTH_MS = 4_000

    def create_job!
      source = @organization.drive_items.create!(name: SecureRandom.hex(8), owner_user: @user, item_type: :file, extension: "wav",
        storage_key: "#{SecureRandom.uuid}.wav", content_type: "audio/wav", file_hash: Digest::SHA256.hexdigest(WAV))
      path = source.absolute_storage_path
      FileUtils.mkdir_p(path.dirname)
      path.binwrite(WAV)
      @paths << path
      job = AiAudioJob.create!(organization: @organization, organization_membership: @membership, ai_audio_submission: @submission, source: source,
        submission_id: @submission.submission_id, state: "running", cloud_transcription_provider: "gemini_transcribe", source_sha256: source.file_hash,
        processing_options: { "transcription" => "cloud", "gemini" => false })
      segment = job.ai_audio_segments.create!(drive_item: source, position: 1, start_ms: 0, end_ms: LENGTH_MS)
      BatchTranscription.new.enqueue!(job, [ segment ], [ part(0, LENGTH_MS) ])
      job.update!(state: "completed")
      job
    end

    def part(from, to)
      { "duration_ms" => to - from, "parts" => [ { "start_ms" => 0, "end_ms" => to - from, "source_start_ms" => from, "source_end_ms" => to } ] }
    end

    # Gateway が長さを拒んだときの、Go の組み直しの報告。
    def split!(batch)
      half = LENGTH_MS / 2
      BatchTranscription.new.fail(batch[:id], batch[:lease_token], { "reason" => "gateway_batch_above_quota", "maximum_audio_ms" => half,
        "replacement" => [ part(0, half), part(half, LENGTH_MS) ] })
    end
  end
end
