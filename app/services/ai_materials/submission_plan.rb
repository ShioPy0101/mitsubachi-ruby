module AiMaterials
  # 一括処理の文字起こしを、最小の要求数で送るための計画。Ruby が「いつ計画してよいか」と結果の保存を、
  # Go が「どうまとめるか」を受け持つ。
  #
  # 分割が終わった録音のバッチは、計画が決まるまで貸し出さない（BatchTranscription#ready_batches）。
  # 次のどちらかになったら計画できる。
  # - submission のすべての録音の前処理が終わった（成功・失敗・利用者による中断を含む）。
  # - 残りの録音の前処理に preparation_timeout_ms の間まったく進展がない。1件の停滞で全体を待たせないため。
  #   遅れて終わった録音は、その分だけで次の計画になる。
  #
  # 計画は保存するまで何も変えないので、Go が途中で止まっても、次に聞かれたときに同じ状態から作り直せる。
  #
  # 計画の保存・要求の組の貸し出し・組み直しは、submission の行のロックで1つずつにする。複数のロックを取るときは
  # 必ず submission → ジョブ → バッチの順にする（逆に取ると互いに待ち合う）。
  class SubmissionPlan
    # ジョブの作成は submission の行を外部キーとして参照するだけなので、互いに待たせない強さにする。
    LOCK = "FOR NO KEY UPDATE"

    def self.lock!(submission)
      submission.lock!(LOCK)
    end

    # ほかの Worker が扱っている submission は待たずに除く。ロックできた id を返す。
    def self.try_lock(ids)
      AiAudioSubmission.where(id: ids).order(:id).lock("#{LOCK} SKIP LOCKED").map(&:id)
    end

    def claim(now: Time.current)
      submission = ready(now).order(:started_at, :id).first
      return unless submission

      batches = unplanned(submission).includes(:ai_audio_job).to_a
      return if batches.empty?

      {
        id: submission.id, organization_id: submission.organization_id,
        request_max_audio_ms: submission.request_max_audio_ms, request_max_recordings: submission.request_max_recordings,
        recordings: batches.group_by(&:ai_audio_job).map do |job, list|
          { job_id: job.id, audio_speed: job.audio_speed, maximum_pause_ms: job.maximum_pause_ms,
            batches: list.map { |batch| { id: batch.id, duration_ms: batch.duration_ms, parts: batch.parts } } }
        end
      }
    end

    # 計画を保存する。payload の batch_ids は計画の元にしたバッチで、その後に増減していたら受け付けない
    # （Go はもう一度読んで計画し直す）。groups は要求ごとの、録音の範囲の一覧。
    # 計画が正しくなければ、元のバッチを1つずつ送る計画に置き換える。同じ誤りを繰り返して止まらないため。
    def save(id, payload)
      ids, groups = payload.values_at("batch_ids", "groups")
      raise BatchTranscription::InvalidResult unless ids.is_a?(Array) && ids.any? && ids.all?(Integer)

      submission = AiAudioSubmission.batch.find(id)
      begin
        store!(submission, ids) { |batches| replace!(submission, batches, groups) }
      rescue BatchTranscription::InvalidResult
        store!(submission, ids) { |batches| isolate!(submission, batches) }
        raise
      end
    end

    # まだ使っていない組の番号。最大値から決めるので、使い終わる（コミットする）まで submission のロックを保つ。
    # 送れない大きさと分かって組み直したバッチにも使う。元の組とまとめ直すとまた大きすぎるので、1つずつ送る。
    def self.next_group(submission)
      lock!(submission)
      batches_of(submission).maximum(:dispatch_group).to_i + 1
    end

    def self.batches_of(submission)
      AiAudioTranscriptionBatch.where(ai_audio_job_id: submission.ai_audio_jobs.select(:id))
    end

    private

    def store!(submission, ids)
      submission.with_lock(LOCK) do
        batches = unplanned(submission).lock.to_a
        raise BatchTranscription::Unavailable unless batches.map(&:id).sort == ids.sort

        yield batches
      end
    end

    # まだ送ったことがなく、計画も無いバッチ。
    def unplanned(submission)
      self.class.batches_of(submission).where(UNPLANNED).order(:ai_audio_job_id, :position)
    end

    UNPLANNED = { state: "queued", dispatch_group: nil, attempts: 0, ai_audio_transcription_request_id: nil }.freeze

    def ready(now)
      preparing = AiAudioJob.preparing.where("ai_audio_jobs.ai_audio_submission_id = ai_audio_submissions.id")
      # 利用者が終えたブラウザ処理は再開を待たない。中断は再開できるので、進展がない時間で判断する。
      if BrowserRun.available?
        preparing = preparing.where("NOT EXISTS (SELECT 1 FROM #{BrowserRun::TABLE} AS run WHERE run.audio_job_id = ai_audio_jobs.id AND run.state = 'ended')")
      end
      waiting = AiAudioTranscriptionBatch.joins(:ai_audio_job).where(UNPLANNED)
        .where("ai_audio_jobs.ai_audio_submission_id = ai_audio_submissions.id")
      AiAudioSubmission.batch.where(waiting.arel.exists).merge(
        AiAudioSubmission.where(preparing.arel.exists.not).or(AiAudioSubmission.where(<<~SQL.squish, now: now))
          GREATEST(ai_audio_submissions.started_at,
            (SELECT max(job.updated_at) FROM ai_audio_jobs AS job WHERE job.ai_audio_submission_id = ai_audio_submissions.id))
            <= CAST(:now AS timestamp) - ai_audio_submissions.preparation_timeout_ms * interval '1 millisecond'
        SQL
      )
    end

    def replace!(submission, batches, groups)
      raise BatchTranscription::InvalidResult unless groups.is_a?(Array) && groups.any?

      jobs = batches.map(&:ai_audio_job).uniq.index_by(&:id)
      planned = Hash.new { |hash, job_id| hash[job_id] = [] }
      groups.each.with_index(1) do |group, number|
        validate_group!(submission, jobs, group)
        group.each { |plan| planned[plan["job_id"]] << [ number, plan ] }
      end
      raise BatchTranscription::InvalidResult unless planned.keys.sort == jobs.keys.sort

      base = self.class.next_group(submission) - 1
      layouts = planned.to_h { |job_id, list| [ jobs.fetch(job_id), layout!(jobs.fetch(job_id), batches, list) ] }
      # 一度も貸し出していないバッチなので、消して作り直しても失う記録はない。
      AiAudioTranscriptionBatch.where(id: batches.map(&:id)).delete_all
      now = Time.current
      layouts.each do |job, list|
        position = job.ai_audio_transcription_batches.maximum(:position).to_i
        list.each.with_index(1) do |(number, plan), index|
          job.ai_audio_transcription_batches.create!(**plan, position: position + index, dispatch_group: base + number, available_at: now)
        end
      end
      audit(submission, "planned", batches, request_count: groups.size, recording_count: jobs.size)
    end

    # 1つの要求に入れてよい組か。送る側の上限（開始時点のポリシー）と、音声速度が同じことを確かめる。
    def validate_group!(submission, jobs, group)
      unless group.is_a?(Array) && group.any? && group.size <= submission.request_max_recordings &&
          group.all? { |plan| plan.is_a?(Hash) && jobs.key?(plan["job_id"]) && plan["duration_ms"].is_a?(Integer) } &&
          group.map { |plan| plan["job_id"] }.uniq.size == group.size &&
          group.map { |plan| jobs.fetch(plan["job_id"]).audio_speed }.uniq.one? &&
          group.sum { |plan| plan["duration_ms"] } + (group.size - 1) * BatchTranscription::PAUSE_MS <= submission.request_max_audio_ms
        raise BatchTranscription::InvalidResult
      end
    end

    # 録音1つ分の新しいバッチ。元のバッチと同じ範囲を、過不足なく順に送ること。
    def layout!(job, batches, list)
      previous = batches.select { |batch| batch.ai_audio_job_id == job.id }
      segments = job.ai_audio_segments.where(id: previous.flat_map(&:segment_ids).uniq).to_a
      plans = BatchTranscription.plan!(list.map(&:last), segments, maximum_pause_ms: job.maximum_pause_ms)
      unless BatchTranscription.source_ranges(plans.flat_map { |plan| plan[:parts] }) == BatchTranscription.source_ranges(previous.flat_map(&:parts))
        raise BatchTranscription::InvalidResult
      end

      list.map(&:first).zip(plans)
    end

    def isolate!(submission, batches)
      base = self.class.next_group(submission)
      batches.each_with_index { |batch, index| batch.update!(dispatch_group: base + index) }
      audit(submission, "plan_rejected", batches, request_count: batches.size, recording_count: batches.map(&:ai_audio_job_id).uniq.size)
    end

    def audit(submission, event, batches, **details)
      details = { submission_id: submission.submission_id, audio_ms: batches.sum(&:duration_ms), unplanned_request_count: batches.size, **details }
      AiAuditEvent.create!(organization_id: submission.organization_id, actor_user_id: submission.organization_membership.user_id,
        event: event, operation: "batch_submission", details: details)
      Rails.logger.info({ event: "audio_submission.#{event}", organization_id: submission.organization_id, **details }.to_json)
    end
  end
end
