require "test_helper"

module AiMaterials
  class SubmissionCompletionTest < ActiveSupport::TestCase
    setup do
      @organization = organizations(:one)
      @actor = users(:one)
      @membership = @actor.active_membership_for(@organization)
      # Go の migration と同じ契約の列だけを作る。
      connection.execute(<<~SQL)
        CREATE TABLE IF NOT EXISTS ai_audio_collection_reviews (audio_job_id bigint PRIMARY KEY, state text NOT NULL DEFAULT 'waiting',
          lease_token text, lease_expires_at timestamptz, input jsonb, result jsonb, error_code text,
          created_at timestamptz NOT NULL DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now(),
          next_attempt_at timestamptz, retry_count integer NOT NULL DEFAULT 0, stage_progress jsonb);
      SQL
      @submission = AiAudioSubmission.create!(organization: @organization, organization_membership: @membership, submission_id: SecureRandom.uuid, processing_mode: "drive", started_at: Time.current)
    end

    test "ジョブがまだ無い処理と、1つでも動いているジョブがある処理は、終わっていない" do
      assert_not settled?
      create_job!("transcription" => "none")
      assert settled?
      running = create_job!({ "transcription" => "none" }, state: "running")
      assert_not settled?
      running.update!(state: "failed")
      assert settled?, "失敗も終わりとして扱う"
    end

    test "文字起こしをする設定では、解析の行がまだ無い区間を終わっていないものとして扱う" do
      job = create_job!("transcription" => "cloud")
      segment = create_segment!(job)
      assert_not settled?

      analysis = segment.create_ai_audio_analysis!(transcription_state: "queued", transcription_method: "cloud", source_sha256: "b" * 64)
      %w[queued running].each do |state|
        analysis.update_columns(transcription_state: state)
        assert_not settled?, state
      end
      analysis.update_columns(transcription_state: "succeeded", summary_state: "queued")
      assert_not settled?, "名前付けが残っている"
      analysis.update_columns(summary_state: "succeeded")
      assert settled?
      analysis.update_columns(transcription_state: "failed", summary_state: "idle")
      assert settled?
    end

    test "まとめて送る文字起こしは、利用枠の回復待ちを含め、すべて終わるまで待つ" do
      job = create_job!("transcription" => "cloud")
      segment = create_segment!(job)
      segment.create_ai_audio_analysis!(transcription_state: "succeeded", transcription_method: "cloud", source_sha256: "b" * 64)
      batch = job.ai_audio_transcription_batches.create!(position: 1, duration_ms: 1000, state: "queued", available_at: Time.current,
        parts: [ { "start_ms" => 0, "end_ms" => 1000, "source_start_ms" => 0, "source_end_ms" => 1000 } ], segment_ids: [ segment.id ])
      %w[queued running quota_waiting].each do |state|
        batch.update_columns(state: state)
        assert_not settled?, state
      end
      %w[completed failed].each do |state|
        batch.update_columns(state: state)
        assert settled?, state
      end
    end

    test "全体補正は、始まる前の待機も終わっていないものとして扱う" do
      job = create_job!("transcription" => "cloud")
      analysis = create_segment!(job).create_ai_audio_analysis!(transcription_state: "succeeded", transcription_method: "cloud", source_sha256: "b" * 64)
      connection.execute("INSERT INTO ai_audio_collection_reviews (audio_job_id) VALUES (#{job.id})")
      %w[waiting running applying].each do |state|
        review!(job, state)
        assert_not settled?, state
      end
      %w[succeeded failed skipped].each do |state|
        review!(job, state)
        assert settled?, state
      end

      # 前の工程が失敗すると、二段階の処理では Go がこの後に待機を失敗へ変える。それ以外では、もう始まらない。
      review!(job, "waiting")
      analysis.update_columns(transcription_state: "failed")
      assert settled?
      job.update!(processing_options: job.processing_options.merge("collection_pipeline" => "two_stage"))
      assert_not settled?
    end

    private

    def connection = ApplicationRecord.connection

    def settled? = SubmissionCompletion.settled(AiAudioSubmission.where(id: @submission.id)).exists?

    def review!(job, state)
      connection.execute("UPDATE ai_audio_collection_reviews SET state = '#{state}' WHERE audio_job_id = #{job.id}")
    end

    def create_job!(options, state: "completed")
      AiAudioJob.create!(organization: @organization, organization_membership: @membership, source: create_audio!, state: state,
        submission_id: @submission.submission_id, ai_audio_submission: @submission, processing_options: options)
    end

    def create_segment!(job)
      job.ai_audio_segments.create!(drive_item: create_audio!, position: 1, start_ms: 0, end_ms: 1000)
    end

    def create_audio!
      @organization.drive_items.create!(name: SecureRandom.hex(8), owner_user: @actor, item_type: :file,
        extension: "wav", storage_key: "#{SecureRandom.uuid}.wav", content_type: "audio/wav")
    end
  end
end
