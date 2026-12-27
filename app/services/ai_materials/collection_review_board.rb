module AiMaterials
  # 全体補正の処理状況を、システム管理者のカンバン向けに読み出す。
  # 状態はすべて既存のもの（Go の全体補正キュー・監査ログ・利用枠の報告）から
  # 組み立て、画面専用の状態は持たない。素材の内容（文字起こし・要約）は返さない。
  class CollectionReviewBoard
    # 完了・失敗・スキップの列に、それぞれ出す件数の上限。
    FINISHED_LIMIT = 30
    # 進行中の列に出す件数の上限。
    ACTIVE_LIMIT = 200
    # リクエスト単位で遡る期間と件数。
    REQUEST_WINDOW = 24.hours
    REQUEST_LIMIT = 50
    # Gateway と同じ推定（3 バイトで 1 トークン）。
    BYTES_PER_TOKEN = 3
    LANES = %w[queued quota_wait retry_wait processing applying succeeded failed skipped].freeze
    REASONS = %w[capacity window alone].freeze
    # 駅名の意思決定の保存。録音ごとの別のリクエストで、枠も文章生成モデルと別なので、
    # まとめて送った文章生成のトークンとリクエスト数には足さない。
    STATION_STAGE = "station_names".freeze

    def initialize(organization_id: nil, submission_id: nil, now: Time.current)
      @organization_id = organization_id.presence&.then { Integer(it) }
      @submission_id = submission_id.presence&.then { it.to_s.match?(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/) ? it : "" }
      @now = now
    end

    def files
      return { lanes: LANES.to_h { [ it, [] ] }, quota: quota(0) } unless CollectionReview.available?

      rows = active_rows + finished_rows
      decisions = latest_decisions(rows.map { it["audio_job_id"] })
      tokens = actual_tokens(rows.map { it["audio_job_id"] })
      lanes = LANES.to_h { [ it, [] ] }
      rows.each do |row|
        card = file_card(row, decisions[row["audio_job_id"]], tokens[row["audio_job_id"]])
        lanes[card[:lane]] << card
      end
      pending = lanes.values_at("queued", "quota_wait", "retry_wait").flatten.sum { it[:estimated_input_tokens] }
      { lanes: lanes, quota: quota(pending) }
    end

    def requests
      return { requests: [], quota: quota(0) } unless CollectionReview.available?

      events = AiAuditEvent.where(operation: "collection_review", event: %w[dispatched stage_saved])
        .where(created_at: (@now - REQUEST_WINDOW)..)
        .where("details ? 'decision_id'")
      events = events.where(organization_id: @organization_id) if @organization_id
      events = events.where("details->>'submission_id' = ?", @submission_id) if @submission_id
      ids = events.where(event: "dispatched").group(Arel.sql("details->>'decision_id'"))
        .order(Arel.sql("max(created_at) DESC")).limit(REQUEST_LIMIT).pluck(Arel.sql("details->>'decision_id'"))
      grouped = AiAuditEvent.where(operation: "collection_review", event: %w[dispatched stage_saved])
        .where("details->>'decision_id' IN (?)", ids.presence || [ "" ])
        .order(:created_at, :id).group_by { it.details["decision_id"] }
      states = review_states(grouped.values.flatten.map(&:audio_job_id).uniq)
      { requests: ids.filter_map { grouped[it] && request_card(it, grouped[it], states) }, quota: quota(nil) }
    end

    private

    def connection
      ApplicationRecord.connection
    end

    BOARD_ROWS = <<~SQL.freeze
      SELECT review.audio_job_id, review.state, review.error_code, review.retry_count,
        review.next_attempt_at, review.updated_at, review.lease_expires_at,
        job.organization_id, job.organization_membership_id, job.submission_id::text AS submission_id,
        organization.name AS organization_name,
        size.segments, size.bytes
      FROM ai_audio_collection_reviews AS review
      JOIN ai_audio_jobs AS job ON job.id = review.audio_job_id
      LEFT JOIN organizations AS organization ON organization.id = job.organization_id
      CROSS JOIN LATERAL (
        SELECT count(*)::int AS segments, coalesce(sum(octet_length(analysis.transcription)), 0)::int AS bytes
        FROM ai_audio_segments AS segment
        LEFT JOIN ai_audio_analyses AS analysis ON analysis.ai_audio_segment_id = segment.id
        WHERE segment.ai_audio_job_id = review.audio_job_id
      ) AS size
      WHERE review.state = ANY($1::text[])
        AND ($2::bigint IS NULL OR job.organization_id = $2::bigint)
        AND ($3::text IS NULL OR job.submission_id::text = $3::text)
      ORDER BY CASE WHEN $4::boolean THEN NULL ELSE coalesce(review.next_attempt_at, review.updated_at) END,
        CASE WHEN $4::boolean THEN review.updated_at END DESC, review.audio_job_id
      LIMIT $5
    SQL
    private_constant :BOARD_ROWS

    # 進行中は待ちの長い順、完了・失敗・スキップは新しい順。
    def active_rows
      select_rows(%w[waiting running applying], finished: false, limit: ACTIVE_LIMIT)
    end

    # 結果ごとに読む。上限を分け合うと、素材のない録音のスキップが続いたときに
    # 調べるべき失敗が履歴から押し出される。
    def finished_rows
      %w[succeeded failed skipped].flat_map { select_rows([ it ], finished: true, limit: FINISHED_LIMIT) }
    end

    def select_rows(states, finished:, limit:)
      connection.select_all(BOARD_ROWS, "AI collection board",
        [ "{#{states.join(',')}}", @organization_id, @submission_id, finished, limit ]).to_a
    end

    def lane(row)
      case row["state"]
      when "waiting"
        next_at = time(row["next_attempt_at"])
        if next_at && next_at > @now
          row["error_code"] == "quota_waiting" ? "quota_wait" : "retry_wait"
        else
          "queued"
        end
      when "running" then "processing"
      when "applying" then "applying"
      when "succeeded" then "succeeded"
      # 補正する素材がなく行わなかったもの。理由は Go が error_code に記録する。
      # 工程だけのスキップ（駅名補正など。stage_progress に残る）では、この状態にならない。
      when "skipped" then "skipped"
      else "failed"
      end
    end

    def file_card(row, decision, tokens)
      {
        lane: lane(row), audio_job_id: row["audio_job_id"], state: row["state"], error_code: row["error_code"],
        retry_count: row["retry_count"], next_attempt_at: iso(row["next_attempt_at"]), updated_at: iso(row["updated_at"]),
        organization_id: row["organization_id"], organization_name: row["organization_name"],
        membership_id: row["organization_membership_id"], submission_id: row["submission_id"],
        segment_count: row["segments"], estimated_input_tokens: row["bytes"].to_i / BYTES_PER_TOKEN,
        decision: decision && {
          decision_id: decision.details["decision_id"], reason: reason(decision.details["reason"]),
          waited_ms: decision.details["waited_ms"], review_count: decision.details["review_count"],
          dispatched_at: decision.created_at.utc.iso8601
        },
        actual_tokens: tokens
      }
    end

    def latest_decisions(job_ids)
      return {} if job_ids.empty?

      AiAuditEvent.where(operation: "collection_review", event: "dispatched", audio_job_id: job_ids)
        .select("DISTINCT ON (audio_job_id) *").order(:audio_job_id, created_at: :desc, id: :desc)
        .index_by(&:audio_job_id)
    end

    # 実績トークンは Gateway が返した使用量。共有されたリクエストは最初の
    # 全体補正にだけ記録されるため、ここでは各全体補正に記録された分を返す。
    def actual_tokens(job_ids)
      return {} if job_ids.empty?

      AiAuditEvent.where(operation: "collection_review", event: "stage_saved", audio_job_id: job_ids)
        .where("details->>'stage' IS DISTINCT FROM ?", STATION_STAGE)
        .group(:audio_job_id)
        .pluck(:audio_job_id, Arel.sql("sum((details->>'input_tokens')::bigint)::bigint"),
          Arel.sql("sum((details->>'output_tokens')::bigint)::bigint"), Arel.sql("sum((details->>'request_count')::int)::int"))
        .to_h { |id, input, output, requests| [ id, { input: input, output: output, requests: requests } ] }
    end

    def review_states(job_ids)
      return {} if job_ids.empty?

      connection.select_rows(<<~SQL, "AI collection board", [ "{#{job_ids.map { Integer(it) }.join(',')}}" ]).to_h
        SELECT audio_job_id, state FROM ai_audio_collection_reviews WHERE audio_job_id = ANY($1::bigint[])
      SQL
    end

    def request_card(id, events, states)
      dispatched = events.select { it.event == "dispatched" }
      saved = events.select { it.event == "stage_saved" && it.details["stage"] != STATION_STAGE }
      first = dispatched.first
      job_ids = dispatched.map(&:audio_job_id).uniq
      primary = saved.find { it.details["request_count"].to_i.positive? }
      {
        decision_id: id, dispatched_at: first.created_at.utc.iso8601, reason: reason(first.details["reason"]),
        waited_ms: first.details["waited_ms"], organization_id: first.organization_id,
        review_count: job_ids.size, submission_count: dispatched.filter_map { it.details["submission_id"] }.uniq.size,
        segment_count: first.details["segment_count"],
        estimated_input_tokens: first.details["estimated_bytes"].to_i / BYTES_PER_TOKEN,
        actual_tokens: primary && { input: primary.details["input_tokens"], output: primary.details["output_tokens"] },
        gateway_request_ids: saved.filter_map { it.details["gateway_request_id"] }.uniq,
        reviews: job_ids.map do |job_id|
          { audio_job_id: job_id, saved: saved.any? { it.audio_job_id == job_id }, state: states[job_id] }
        end
      }
    end

    # 推定は送信待ちの全体補正の入力トークン。実績は Gateway が最後に報告した
    # 使用量と上限（利用枠の台帳は Gateway にだけある）。
    def quota(pending_tokens)
      status = AiProviderQuotaStatus.current&.summary
      { estimated_pending_input_tokens: pending_tokens, reported: status }
    end

    def reason(value)
      REASONS.include?(value) ? value : nil
    end

    def time(value)
      value.is_a?(String) ? Time.zone.parse(value) : value
    end

    def iso(value)
      time(value)&.utc&.iso8601
    end
  end
end
