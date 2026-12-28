require "test_helper"

module AiMaterials
  class SubmissionPlanTest < ActiveSupport::TestCase
    setup do
      @organization = organizations(:one)
      @membership = users(:one).active_membership_for(@organization)
      configure_ai!(@organization, { "enabled" => true, "transcription" => "cloud" }, provider: "gemini_transcribe").update!(batch_processing_enabled: true)
      @submission = create_submission!
      @plan = SubmissionPlan.new
      @queue = BatchTranscription.new
      @paths = []
    end

    teardown { @paths.each { |path| FileUtils.rm_f(path) } }

    test "すべての録音の前処理が終わるまで計画も貸し出しもしない" do
      first = create_job!(length: 2_000)
      waiting = create_job!(length: nil)
      assert_nil @plan.claim
      assert_empty @queue.lease(limit: 10, per_owner: 10)
      assert_nil @queue.claim
      assert_empty @queue.lease_groups(limit: 10)
      assert first.status_json.fetch(:waiting_for_submission)

      # 失敗した録音は、残りの録音を待たせない。
      waiting.update!(state: "failed", error_code: "split_failed")
      claimed = @plan.claim
      assert_equal [ first.id ], claimed.fetch(:recordings).pluck(:job_id)
      assert_equal [ @submission.request_max_audio_ms, @submission.request_max_recordings ], claimed.values_at(:request_max_audio_ms, :request_max_recordings)
    end

    test "進展のない録音は待ち時間の後に置いて始め、遅れて終わった録音はその分だけで計画する" do
      create_job!(length: 2_000)
      late = create_job!(length: nil)
      timeout = @submission.preparation_timeout_ms / 1000
      AiAudioJob.update_all(updated_at: (timeout - 60).seconds.ago)
      @submission.update_columns(started_at: 1.day.ago)
      assert_nil @plan.claim
      AiAudioJob.update_all(updated_at: (timeout + 1).seconds.ago)
      save!(@plan.claim) { |plans| [ plans ] }

      finish!(late, 3_000)
      claimed = @plan.claim
      assert_equal [ late.id ], claimed.fetch(:recordings).pluck(:job_id)
      save!(claimed) { |plans| [ plans ] }
      assert_equal [ 1, 2 ], batches.pluck(:dispatch_group).sort
    end

    test "計画した組をまとめて貸し出し、作り直した範囲は元と同じ" do
      jobs = [ 2_000, 3_000, 4_000 ].map { |length| create_job!(length: length) }
      claimed = @plan.claim
      ranges = -> { batches.order(:ai_audio_job_id, :position).map { |batch| [ batch.ai_audio_job_id, BatchTranscription.source_ranges(batch.parts) ] } }
      before = ranges.call
      save!(claimed) { |plans| [ plans.first(2), plans.last(1) ] }
      assert_equal before, ranges.call
      assert_nil @plan.claim
      assert_empty @queue.lease(limit: 10, per_owner: 10), "計画した要求は時間窓の貸し出しに混ぜない"

      leased = @queue.lease_groups(limit: 1)
      assert_equal jobs.first(2).map(&:id), leased.pluck(:job_id)
      assert_equal [ [ @submission.id, 1 ] ], leased.map { |job| job.values_at(:submission_id, :dispatch_group) }.uniq
      assert_equal [ jobs.last.id ], @queue.lease_groups(limit: 10).pluck(:job_id)
      assert_empty @queue.lease_groups(limit: 10)
      assert_equal [ 2, 3 ], AiAuditEvent.find_by!(event: "planned", operation: "batch_submission").details.values_at("request_count", "recording_count")

      # 利用枠を待った後や Go の再起動の後も、同じ組で続ける。
      leased.each { |job| @queue.fail(job[:id], job[:lease_token], { "quota" => true, "reason" => "quota_rpm", "retry_at" => 1.minute.from_now.iso8601 }) }
      travel 2.minutes do
        assert_equal jobs.first(2).map(&:id), @queue.lease_groups(limit: 10).pluck(:job_id)
      end
    end

    test "1つの録音を複数の要求に分けられる" do
      job = create_job!(length: 4_000)
      claimed = @plan.claim
      part = ->(from, to) { { "job_id" => job.id, "duration_ms" => to - from, "parts" => [ { "start_ms" => 0, "end_ms" => to - from, "source_start_ms" => from, "source_end_ms" => to } ] } }
      @plan.save(claimed[:id], { "batch_ids" => ids(claimed), "groups" => [ [ part.(0, 1_500) ], [ part.(1_500, 4_000) ] ] })
      assert_equal [ [ 1, 1, 1_500 ], [ 2, 2, 2_500 ] ], batches.order(:position).pluck(:position, :dispatch_group, :duration_ms)
    end

    test "正しくない計画は、元のバッチを1つずつ送る計画に置き換えて止まらない" do
      @submission.update!(request_max_recordings: 1)
      create_job!(length: 2_000)
      create_job!(length: 3_000)
      claimed = @plan.claim
      original = batches.ids.sort
      assert_raises(BatchTranscription::InvalidResult) { save!(claimed) { |plans| [ plans ] } }
      assert_equal original, batches.ids.sort
      assert_equal [ 1, 2 ], batches.pluck(:dispatch_group).sort
      assert AiAuditEvent.exists?(event: "plan_rejected", operation: "batch_submission")
    end

    test "範囲の欠けや長さの超過を受け付けない" do
      @submission.update!(request_max_audio_ms: 5_000)
      create_job!(length: 2_000)
      create_job!(length: 2_900)
      claimed = @plan.claim
      # 2,000 + 2,900 に録音の間の無音 250 を足すと上限を超える。
      assert_raises(BatchTranscription::InvalidResult) { save!(claimed) { |plans| [ plans ] } }

      other = create_submission!
      create_job!(length: 2_000, submission: other)
      claimed = @plan.claim
      assert_equal other.id, claimed[:id]
      assert_raises(BatchTranscription::InvalidResult) do
        save!(claimed) do |plans|
          plans.first["duration_ms"] = 1_000
          plans.first["parts"].first.merge!("end_ms" => 1_000, "source_end_ms" => 1_000)
          [ plans ]
        end
      end
    end

    test "読んだ後にバッチが増えた計画は保存せず、もう一度計画できる" do
      create_job!(length: 2_000)
      claimed = @plan.claim
      create_job!(length: 3_000)
      assert_raises(BatchTranscription::Unavailable) { save!(claimed) { |plans| [ plans ] } }
      assert_equal [ nil, nil ], batches.pluck(:dispatch_group)
      assert_equal 2, @plan.claim.fetch(:recordings).size
    end

    test "素材を文字起こしの後に作る録音は、候補がそろったところで前処理を終えたものとして計画する" do
      deferred = [ 2_000, 3_000 ].map { |length| create_job!(length: length) }
      # 1件目は候補がそろって文字起こしを待ち、2件目はまだ候補を受け取っている。
      deferred.first.update!(state: "running", material_phase: "transcribing")
      deferred.last.update!(state: "running", material_phase: "candidates")
      assert_nil @plan.claim
      assert_empty MaterialFinalization.ready.where(id: deferred.map(&:id))

      deferred.last.update!(material_phase: "transcribing")
      save!(@plan.claim) { |plans| [ plans ] }
      assert_equal deferred.map(&:id), @queue.lease_groups(limit: 10).pluck(:job_id)
      batches.update_all(state: "completed")
      assert_equal deferred.map(&:id), MaterialFinalization.ready.order(:id).ids
    end

    test "ドライブ統合型のバッチは従来どおり待たずに貸し出す" do
      drive = create_submission!(mode: "drive")
      job = create_job!(length: 2_000, submission: drive)
      create_job!(length: nil, submission: drive)
      assert_nil @plan.claim
      assert_equal [ job.id ], @queue.lease(limit: 10, per_owner: 10).pluck(:job_id)
    end

    private

    def batches
      SubmissionPlan.batches_of(@submission)
    end

    def ids(claimed)
      claimed.fetch(:recordings).flat_map { |recording| recording.fetch(:batches).pluck(:id) }
    end

    # Go が返す形にして保存する。ブロックは録音ごとの計画を要求の組に分ける。
    def save!(claimed)
      plans = claimed.fetch(:recordings).map do |recording|
        batch = recording.fetch(:batches).sole
        { "job_id" => recording[:job_id], "duration_ms" => batch[:duration_ms], "parts" => batch[:parts].map(&:dup) }
      end
      @plan.save(claimed[:id], { "batch_ids" => ids(claimed), "groups" => yield(plans) })
    end

    def create_submission!(mode: "batch")
      settings = mode == "batch" ? { request_max_audio_ms: 3_599_000, request_max_recordings: 20, preparation_timeout_ms: 3_600_000 } : {}
      AiAudioSubmission.create!(organization: @organization, organization_membership: @membership, submission_id: SecureRandom.uuid,
        processing_mode: mode, started_at: Time.current, **settings)
    end

    # length が nil の録音は前処理の途中。
    def create_job!(length:, submission: @submission)
      content = "RIFF" + [ 36 ].pack("V") + "WAVEfmt " + [ 16, 1, 1, 8000, 16000, 2, 16 ].pack("VvvVVvv") + "data" + [ 0 ].pack("V")
      source = @organization.drive_items.create!(name: SecureRandom.hex(8), owner_user: users(:one), item_type: :file, extension: "wav",
        storage_key: "#{SecureRandom.uuid}.wav", content_type: "audio/wav", file_hash: Digest::SHA256.hexdigest(content))
      path = source.absolute_storage_path
      FileUtils.mkdir_p(path.dirname)
      path.binwrite(content)
      @paths << path
      job = AiAudioJob.create!(organization: @organization, organization_membership: @membership, ai_audio_submission: submission, source: source,
        submission_id: submission.submission_id, state: "running", cloud_transcription_provider: "gemini_transcribe", source_sha256: source.file_hash,
        processing_options: { "transcription" => "cloud", "gemini" => false })
      finish!(job, length) if length
      job
    end

    def finish!(job, length)
      segment = job.ai_audio_segments.create!(drive_item: job.source, position: 1, start_ms: 0, end_ms: length)
      part = { "start_ms" => 0, "end_ms" => length, "source_start_ms" => 0, "source_end_ms" => length }
      @queue.enqueue!(job, [ segment ], [ { "duration_ms" => length, "parts" => [ part ] } ])
      job.update!(state: "completed")
    end
  end
end
