require "test_helper"

module AiMaterials
  # 一括文字起こしの結果ごとに、テナントの利用量として何が残るか。送信の実績（usage の行と監査）は、返還しても消さない。
  class BatchUsageRefundTest < ActiveSupport::TestCase
    setup do
      @organization = organizations(:one)
      @membership = users(:one).active_membership_for(@organization)
      configure_ai!(@organization, { "enabled" => true, "transcription" => "cloud" }, provider: "gemini_transcribe")
      @queue = BatchTranscription.new
      @paths = []
      # 貸し出しの期限切れまで進めても、数える日（UTC）が変わらないようにする。
      travel_to Time.current.utc.beginning_of_day + 12.hours
    end

    teardown { @paths.each { |path| FileUtils.rm_f(path) } }

    test "正常に完了した処理だけを確定する" do
      job = create_job!([ [ 0, 2_000 ] ])
      lease = permitted_lease!
      assert_equal 2_000, used, "処理中は予約として数える"
      complete!(lease)
      assert_equal 2_000, used
      assert_equal [ "consumed" ], usages(job).pluck(:state)
    end

    {
      "提供元のAPIエラー" => { "reason" => "provider_error", "failure_source" => "gemini", "provider_status" => 503, "gateway_status" => 502, "retryable" => true },
      "提供元は200でGatewayが422の応答形式不正" => { "reason" => "provider_invalid_json", "failure_source" => "gemini", "provider_status" => 200, "gateway_status" => 422, "retryable" => false },
      "提供元のタイムアウト" => { "reason" => "provider_timeout", "failure_source" => "gemini", "gateway_status" => 502, "retryable" => true },
      "システム内部のエラー" => { "reason" => "prepare_failed", "retryable" => false }
    }.each do |description, failure|
      test "#{description}による最終失敗は利用枠を返し、送信の実績は残す" do
        job = create_job!([ [ 0, 2_000 ] ])
        lease = permitted_lease!
        @queue.fail(lease[:id], lease[:lease_token], failure.merge("request_count" => 1))
        assert_equal 0, used
        assert_equal [ [ "unknown", 2_000 ] ], usages(job).pluck(:state, :audio_ms)
        assert usages(job).sole.admitted_at
        assert_equal failure.fetch("reason"), AiAuditEvent.find_by!(audio_job_id: job.id, event: "failed").details.fetch("reason")
      end
    end

    test "Rubyが受け付けられない結果と、Workerの停止による失敗も返す" do
      rejected = create_job!([ [ 0, 2_000 ] ])
      lease = permitted_lease!
      answers = @queue.report_all([ { "id" => lease[:id], "lease_token" => lease[:lease_token], "outcome" => "completed", "payload" => { "words" => nil } } ])
      assert_equal [ "invalid" ], answers.pluck(:status)
      assert_equal [ "unknown" ], usages(rejected).pluck(:state)
      assert_equal 0, used

      stopped = create_job!([ [ 0, 2_000 ] ])
      BatchTranscription::MAX_ATTEMPTS.times do
        permitted_lease!
        assert_equal 2_000, used, "再実行を待つ間も予約を保つ"
        travel BatchTranscription::LEASE + 1.second
      end
      assert_nil @queue.claim
      assert_equal "failed", stopped.ai_audio_transcription_batches.sole.state
      assert_equal 0, used
    end

    test "自動の再試行は同じ予約を使い、待つ間も同時実行で上限を超えない" do
      configure_ai!(@organization, cloud_audio_daily_ms: 2_000)
      job = create_job!([ [ 0, 2_000 ] ])
      lease = permitted_lease!
      other = create_job!([ [ 0, 2_000 ] ])
      @queue.fail(lease[:id], lease[:lease_token], { "reason" => "provider_error", "failure_source" => "gemini", "provider_status" => 503,
        "retryable" => true, "retry_at" => 5.seconds.from_now.iso8601 })
      assert_equal "deferred", permit!(@queue.claim).fetch(:status)

      travel 10.seconds
      complete!(permitted_lease!)
      assert_equal [ "consumed" ], usages(job).pluck(:state)
      assert_empty usages(other)
      assert_equal 2_000, used
    end

    test "最終失敗の後に再開しても、同じ素材の利用量は1回だけ確定する" do
      configure_ai!(@organization, cloud_audio_daily_ms: 2_000)
      job = create_job!([ [ 0, 2_000 ] ])
      lease = permitted_lease!
      @queue.fail(lease[:id], lease[:lease_token], { "reason" => "provider_error", "failure_source" => "gemini", "retryable" => true })
      assert_equal 0, used
      assert @queue.retry(job)
      complete!(permitted_lease!)
      assert_equal %w[unknown consumed], usages(job).order(:id).pluck(:state)
      assert_equal 2_000, used
    end

    test "一部の素材だけが成功したら、その素材の分だけを確定する" do
      job = create_job!([ [ 0, 2_000 ], [ 2_000, 5_000 ] ], batches: [ [ 0, 2_000 ], [ 2_000, 5_000 ] ])
      first = permitted_lease!
      second = permitted_lease!
      assert_equal 5_000, used
      complete!(first)
      @queue.fail(second[:id], second[:lease_token], { "reason" => "provider_timeout", "failure_source" => "gemini", "retryable" => true })
      assert_equal 2_000, used
      assert_equal [ [ "consumed", 2_000 ], [ "unknown", 3_000 ] ], usages(job).order(:audio_ms).pluck(:state, :audio_ms)
    end

    test "1つの素材を複数の要求に分けて一部が失敗したら、残りの要求が終わった後に予約を残さない" do
      job = create_job!([ [ 0, 4_000 ] ], batches: [ [ 0, 1_500 ], [ 1_500, 4_000 ] ])
      first = permitted_lease!
      @queue.fail(first[:id], first[:lease_token], { "reason" => "provider_error", "failure_source" => "gemini", "retryable" => true })
      second = permitted_lease!
      assert_equal 4_000, used, "残りの要求が動いている間は予約として数える"
      complete!(second)
      assert_equal 0, used
      assert_equal %w[unknown unknown], usages(job).pluck(:state)

      assert @queue.retry(job)
      complete!(permitted_lease!)
      assert_equal "succeeded", job.ai_audio_segments.sole.ai_audio_analysis.transcription_state
      assert_equal 4_000, used
    end

    test "送った後に利用者が元音声を取り下げたら返さず、提供元が失敗していれば取り下げの後でも返す" do
      withdrawn = create_job!([ [ 0, 2_000 ] ])
      lease = permitted_lease!
      withdrawn.source.update!(deleted_at: Time.current)
      assert_raises(BatchTranscription::Unavailable) { complete!(lease) }
      travel BatchTranscription::LEASE + 1.second
      assert_nil @queue.claim
      assert_equal [ [ "unknown", false ] ], usages(withdrawn).pluck(:state, :refund_on_failure)
      assert_equal "source_unavailable", withdrawn.ai_audio_segments.sole.ai_audio_analysis.error_code
      assert_equal 2_000, used

      failed = create_job!([ [ 0, 3_000 ] ])
      lease = permitted_lease!
      failed.source.update!(deleted_at: Time.current)
      @queue.fail(lease[:id], lease[:lease_token], { "reason" => "provider_error", "failure_source" => "gemini", "retryable" => true })
      assert_equal 2_000, used
    end

    private

    def used
      AiAudioAnalysisUsage.period_totals(@organization.id, "transcription", :audio_ms, { daily: Time.current.utc.beginning_of_day }).fetch(:daily)
    end

    def usages(job)
      AiAudioAnalysisUsage.where(ai_audio_analysis_id: AiAudioAnalysis.where(ai_audio_segment_id: job.ai_audio_segments.select(:id)).select(:id))
    end

    def permit!(lease)
      @queue.permit_all([ { "id" => lease[:id], "lease_token" => lease[:lease_token] } ]).sole
    end

    def permitted_lease!
      @queue.claim.tap { |lease| assert_equal "permitted", permit!(lease).fetch(:status) }
    end

    # Go の結果。範囲ごとに1語を返す。
    def complete!(lease)
      words = lease[:parts].map.with_index do |part, index|
        from = part.fetch("source_start_ms") + 100
        { "index" => index, "text" => "東京", "provider_start_ms" => part.fetch("start_ms") + 100, "provider_end_ms" => part.fetch("start_ms") + 500,
          "timing" => "timed", "start_ms" => from, "end_ms" => from + 400, "bound_start_ms" => from, "bound_end_ms" => from + 400 }
      end
      timeline = lease[:parts].map do |part|
        { "sent_start_ms" => part["start_ms"], "sent_end_ms" => part["end_ms"], "source_start_ms" => part["source_start_ms"], "source_end_ms" => part["source_end_ms"] }
      end
      @queue.complete(lease[:id], lease[:lease_token], { "words" => words, "timeline" => timeline, "request_ms" => lease[:duration_ms], "provider_times" => "provider" })
    end

    # batches は要求ごとの元音声の範囲。省略すると全体を1つの要求で送る。
    def create_job!(ranges, batches: [ [ ranges.first.first, ranges.last.last ] ])
      content = "RIFF" + [ 36 ].pack("V") + "WAVEfmt " + [ 16, 1, 1, 8000, 16000, 2, 16 ].pack("VvvVVvv") + "data" + [ 0 ].pack("V")
      source = @organization.drive_items.create!(name: SecureRandom.hex(8), owner_user: users(:one), item_type: :file, extension: "wav",
        storage_key: "#{SecureRandom.uuid}.wav", content_type: "audio/wav", file_hash: Digest::SHA256.hexdigest(content))
      path = source.absolute_storage_path
      FileUtils.mkdir_p(path.dirname)
      path.binwrite(content)
      @paths << path
      job = AiAudioJob.create!(organization: @organization, organization_membership: @membership, source: source,
        submission_id: SecureRandom.uuid, state: "completed", cloud_transcription_provider: "gemini_transcribe", source_sha256: source.file_hash,
        processing_options: { "transcription" => "cloud", "gemini" => false })
      segments = ranges.map.with_index(1) { |(from, to), position| job.ai_audio_segments.create!(drive_item: source, position: position, start_ms: from, end_ms: to) }
      @queue.enqueue!(job, segments, batches.map { |from, to|
        { "duration_ms" => to - from, "parts" => [ { "start_ms" => 0, "end_ms" => to - from, "source_start_ms" => from, "source_end_ms" => to } ] }
      })
      job
    end
  end
end
