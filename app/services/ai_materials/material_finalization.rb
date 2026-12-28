module AiMaterials
  # 一括文字起こしのジョブの素材を、文字起こしの後に確定して作る。
  #
  # 無音だけで素材を確定すると、文の途中の長い間で切れる。そこで分割（WorkerJobs）は区間を候補として受け取るだけにし、
  # すべての文字起こしが終わってから、次の順に進める。Go は claim から complete までを1つのリースで行う。
  #   1. claim    … 境界を規則で判定する（MaterialBoundaries）。決めきれない境界があれば、尋ねる内容を Go に渡す
  #   2. decide   … Go が意思決定モデルに1回だけ尋ねた答えを受け取り、区間を確定する。失敗していれば候補のまま確定する
  #   3. append / complete … Go が元音声から作った確定後の素材のファイルを登録し、待たせていた要約・全体補正を始める
  #
  # 文字起こしに送る音声は候補の段階で決まり、ここでは変えない。境界の判断のために文字起こしをやり直すこともない。
  # 確定した区間は boundary_review に残すので、途中で止まっても同じ区間の続きから作り、モデルに尋ね直さない。
  class MaterialFinalization
    include MaterialPublishing

    LEASE = WorkerJobs::LEASE
    OPERATION = "material_boundary".freeze
    # 1録音で尋ねる境界の上限。要求は1録音に1回だけなので、超えた分は維持する。
    MAX_QUESTIONS = 60
    # 尋ねるときに渡す、境界の前後の文字数と、さらに外側の文脈の文字数。
    EDGE_CHARS = 80
    CONTEXT_CHARS = 60
    # 境界の両側で、時刻を確かめる語の数。
    EDGE_WORDS = 2
    # 監査イベントに並べる境界の上限。全件は boundary_review にある。
    AUDIT_BOUNDARIES = 200
    # 尋ねる順。結合の見込みが高いものから。
    ASK_ORDER = %w[continuation_head dependent_tail_uncertain punctuation_doubtful no_sentence_end noun_end].freeze
    POST_DESTINATION = %r{\Ahttps://generativelanguage\.googleapis\.com/v1beta/decisions\z}
    POST_KEYS = %w[destination sent_at gateway_request_id provider_request_id status body responded_at response response_omitted verdict
      failure_code validation provider_state provider_state_absent input_tokens output_tokens].freeze
    CODE = /\A[a-z0-9_]{1,64}\z/
    UUID = /\A[0-9a-f-]{36}\z/i

    # 素材を文字起こしの後に作るジョブか。一括文字起こし以外は、素材のファイルを文字起こしに使うか、文字起こしをしない。
    # 途中まで受け取った候補は、設定を変えても同じ形で続ける。MITSUBACHI_AI_BOUNDARY_REVIEW=0 で、分割と同時に作る。
    def self.defers?(job)
      return true if job.material_phase == "candidates"

      ENV["MITSUBACHI_AI_BOUNDARY_REVIEW"] != "0" && job.material_phase.nil? && job.batch_transcription? && !job.naming_only? &&
        job.ai_audio_segments.none?
    end

    # 文字起こしがすべて終わった（成功・失敗・取り消し）ジョブと、素材を作る途中で失敗して再試行を待つジョブ。
    # 前者は行に印を付けず、バッチの状態から毎回求める。終わり方が多く、印を付け忘れると素材が作られないため。
    def self.ready
      unfinished = AiAudioTranscriptionBatch.where("ai_audio_transcription_batches.ai_audio_job_id = ai_audio_jobs.id")
        .where(state: BatchTranscription::UNFINISHED_STATES)
      AiAudioJob.where(material_phase: "transcribing", state: "running").where(unfinished.arel.exists.not)
        .or(AiAudioJob.where(material_phase: "finalizing", state: "queued"))
    end

    # @return [Hash, nil] 作業の内容。boundaries があれば尋ねてから decide を呼び、無ければ intervals のファイルを作る
    def claim
      10.times do
        result = AiAudioJob.transaction do
          job = self.class.ready.order(:id).lock("FOR UPDATE OF ai_audio_jobs SKIP LOCKED").first
          next :empty unless job
          # 候補を選んでからロックするまでに、文字起こしの再試行が始まっていることがある。
          next unless self.class.ready.exists?(job.id)

          begin
            source, = authorized_items!(job)
            source_path = AudioSource.source_path!(source)
          rescue ActiveRecord::RecordNotFound, AudioSource::Unsupported, AudioSource::TooLarge, BrowserVad::Invalid, WorkerJobs::NotAuthorized
            job.update!(state: "failed", material_phase: "finalizing", split_stage: nil, error_code: "source_unavailable")
            audit(job, "failed", "split", reason: "source_unavailable", stage: "materials")
            next
          end
          job.update!(state: "running", material_phase: "finalizing", split_stage: "generating", error_code: nil,
            lease_token: SecureRandom.uuid, lease_expires_at: LEASE.from_now)
          { id: job.id, organization_id: job.organization_id, source_path: source_path, lease_token: job.lease_token,
            bitrate_kbps: ProcessingOptions::DEFAULTS.merge(job.processing_options || {}).fetch("bitrate_kbps"), **prepare!(job) }
        end
        return if result == :empty
        return result if result
      end
      nil
    end

    # 意思決定モデルの答え、または尋ねられなかった理由を受け取り、区間を確定する。
    # 応答が届かず Go が呼び直しても、確定済みの区間をそのまま返す。
    def decide(job_id:, token:, payload:)
      raise WorkerJobs::InvalidOutput unless payload.is_a?(Hash)

      job = AiAudioJob.find(job_id)
      job.with_lock do
        verify_finalizing!(job, token)
        settle!(job, job.boundary_review, payload) unless settled?(job)
        job.update!(lease_expires_at: LEASE.from_now)
        materials(job)
      end
    end

    def append(job_id:, token:, offset:, intervals:, files:)
      raise WorkerJobs::InvalidOutput if intervals.blank?

      publish(job_id, token, offset, intervals, files) do |job, folder, _rows|
        job.update!(output_folder: folder, lease_expires_at: LEASE.from_now)
      end
    end

    # @param metrics [Hash] encode_ms（ファイルを作るのにかかった時間）。記録だけに使う
    def complete(job_id:, token:, offset:, intervals:, files:, metrics: {})
      publish(job_id, token, offset, intervals, files) do |job, folder, rows|
        raise WorkerJobs::InvalidOutput unless rows.none? { |segment| segment.drive_item_id == job.source_id }

        job.update!(state: "completed", material_phase: "finalized", output_folder: folder, split_stage: nil, lease_token: nil, lease_expires_at: nil)
        audit(job, "completed", "material_publish", segment_count: rows.size, material_count: rows.size,
          material_ms: rows.sum { |segment| segment.end_ms - segment.start_ms }, **metrics.slice(:encode_ms))
        # 要約の予約は素材の数で数えるので、区間が確定するまで待たせていた。
        AiAudioAnalysis.where(ai_audio_segment_id: rows.map(&:id), transcription_state: "succeeded").order(:id).each do |analysis|
          analysis.with_lock { SegmentAnalyses.new.enqueue_requested_summary!(analysis) }
        end
      end
    end

    def fail(job_id:, token:)
      job = AiAudioJob.find(job_id)
      job.with_lock do
        verify_finalizing!(job, token)
        job.update!(state: "failed", error_code: "split_failed", lease_token: nil, lease_expires_at: nil)
        audit(job, "failed", "split", reason: "split_failed", stage: "materials")
      end
    end

    private

    def verify_finalizing!(job, token)
      verify_lease!(job, token)
      raise WorkerJobs::InvalidLease unless job.material_phase == "finalizing"
    end

    def settled?(job)
      job.boundary_review&.key?("segments") == true
    end

    # 確定後の区間と、その先頭からいくつのファイルを作り終えたか。
    def materials(job)
      rows = job.ai_audio_segments.order(:position).pluck(:start_ms, :end_ms, :drive_item_id)
      { intervals: rows.map { |start_ms, end_ms, _| [ start_ms, end_ms ] }, published_segments: rows.count { |_, _, item| item != job.source_id } }
    end

    # 境界を規則で判定する。尋ねるものが無ければここで確定する。
    def prepare!(job)
      return materials(job) if settled?(job)

      review, questions = evaluate(job)
      job.update!(boundary_review: review)
      return { boundaries: questions } if questions.any?

      settle!(job, review, {})
      materials(job)
    end

    def evaluate(job)
      segments = job.ai_audio_segments.order(:position).includes(:ai_audio_analysis).to_a
      sides = segments.map do |segment|
        analysis = segment.ai_audio_analysis
        MaterialBoundaries::Side.new(start_ms: segment.start_ms, end_ms: segment.end_ms, text: analysis&.transcription.to_s.strip,
          transcribed: analysis&.transcription_state == "succeeded")
      end
      edges = EdgeTimes.new(job, segments)
      padding = job.browser_vad ? 0 : ProcessingOptions::DEFAULTS.merge(job.processing_options || {}).fetch("padding_ms")
      boundaries = sides.each_cons(2).with_index.map do |(left, right), index|
        silence_ms = right.start_ms - left.end_ms + padding * 2
        uncertain = edges.uncertain?(index)
        verdict, reason = MaterialBoundaries.judge(left, right, silence_ms: silence_ms, uncertain_times: uncertain, missing: edges.missing?(index))
        { "id" => index + 1, "silence_ms" => silence_ms, "uncertain_times" => uncertain, "left" => left.text.last(EDGE_CHARS),
          "right" => right.text.first(EDGE_CHARS), "rule" => verdict, "reason" => reason }
      end
      asked = boundaries.select { |boundary| boundary["rule"] == "ask" }.sort_by { |boundary| [ ASK_ORDER.index(boundary["reason"]), boundary["silence_ms"], boundary["id"] ] }
      asked.drop(MAX_QUESTIONS).each { |boundary| boundary.merge!("rule" => "keep", "reason" => "question_limit") }
      questions = asked.first(MAX_QUESTIONS).map do |boundary|
        index = boundary["id"] - 1
        # 前後の素材が短く、境界の近くの文だけでは文脈が分からないときに、その外側の発話を添える。
        before = sides[index - 1].text.last(CONTEXT_CHARS) if index.positive? && sides[index].text.length <= EDGE_CHARS
        after = sides[index + 2]&.text&.first(CONTEXT_CHARS) if sides[index + 1].text.length <= EDGE_CHARS
        { **boundary.slice("id", "left", "right", "silence_ms", "uncertain_times"), "before" => before.presence, "after" => after.presence }
      end
      [ { "version" => 1, "candidates" => segments.map { |segment| [ segment.start_ms, segment.end_ms ] }, "boundaries" => boundaries }, questions ]
    end

    # 規則とモデルの判断から区間を確定し、候補の行を結合して、判断の記録を残す。
    def settle!(job, review, payload)
      failure = payload["failure"] if payload["failure"].is_a?(Hash)
      answers = failure ? {} : answers_in(payload)
      boundaries = review.fetch("boundaries").map { |boundary| boundary.merge(resolve(boundary, answers[boundary["id"]], failure)) }
      candidates = review.fetch("candidates")
      groups, refused = MaterialBoundaries.group(candidates, boundaries.map { |boundary| boundary["result"] == "merge" })
      refused.each { |index| boundaries[index].merge!("result" => "keep", "final_reason" => "over_limit") }
      merge_segments!(job, groups) if groups.size < candidates.size
      model = { "asked" => boundaries.count { |boundary| boundary["rule"] == "ask" }, "model" => AnalysisWorker.model_name(payload["model"]),
        "gateway_request_id" => request_id(payload, failure), "failure_code" => failure && failure_code(failure) }.compact
      job.update!(boundary_review: review.merge("boundaries" => boundaries, "decision" => model, "decided_at" => Time.current.utc.iso8601,
        "segments" => groups.map { |group| [ candidates[group.first].first, candidates[group.last].last ] }))
      record!(job, payload, failure, candidates, boundaries, groups, model)
    end

    # result … 採用した結果、final_reason … その理由、decided_by … 規則・モデル・（モデルの答えを使えず）維持
    def resolve(boundary, answer, failure)
      unless boundary["rule"] == "ask"
        return { "result" => boundary["rule"], "final_reason" => boundary["reason"], "decided_by" => "rule" }
      end
      return { "result" => "keep", "final_reason" => failure ? "model_failed" : "unanswered", "decided_by" => "fallback" } unless answer

      sure = answer["choice"] == answer["outcome"]
      { "result" => answer["outcome"], "final_reason" => sure ? "model_#{answer["outcome"]}" : "model_unsure", "decided_by" => "model",
        "choice" => answer["choice"], "probability" => answer["probability"] }
    end

    # 形の合わない答えは、答えが無いものとして維持に倒す。
    def answers_in(payload)
      Array(payload["decisions"]).grep(Hash).select do |answer|
        answer["id"].is_a?(Integer) && %w[merge keep].include?(answer["choice"]) && [ answer["choice"], "keep" ].include?(answer["outcome"]) &&
          answer["probability"].is_a?(Numeric) && answer["probability"].between?(0, 1)
      end.index_by { |answer| answer["id"] }
    end

    # 候補の行を組ごとに先頭の1行にまとめる。文字起こしと利用量は送った単位（候補）で既に記録されているので、作り直さずに
    # 付け替える。利用量の行は合計しない（音声時間も、確保・消費の状態も変えない）。
    def merge_segments!(job, groups)
      segments = job.ai_audio_segments.order(:position).includes(:ai_audio_analysis).to_a
      replaced = {}
      merged = groups.select { |group| group.size > 1 }.map do |group|
        first, *rest = members = segments.values_at(*group)
        rest.each { |segment| replaced[segment.id] = first.id }
        ranges = TranscriptWords.merge_ranges(members.flat_map do |segment|
          RecognitionRanges.for(segment).map { |range| range.map { |ms| ms + segment.start_ms - first.start_ms } }
        end)
        analyses = members.map(&:ai_audio_analysis)
        AiAudioTranscriptWord.where(ai_audio_segment_id: rest.map(&:id)).update_all(ai_audio_segment_id: first.id)
        AiAudioAnalysisUsage.where(ai_audio_analysis_id: analyses.drop(1).map(&:id)).update_all(ai_audio_analysis_id: analyses.first.id)
        AiAudioAnalysis.where(id: analyses.drop(1).map(&:id)).delete_all
        AiAudioSegment.where(id: rest.map(&:id)).delete_all
        first.update!(end_ms: rest.last.end_ms, recognition_ranges: ranges)
        [ first, analyses ]
      end
      job.ai_audio_transcription_batches.where("segment_ids && ARRAY[?]::bigint[]", replaced.keys).each do |batch|
        batch.update!(segment_ids: batch.segment_ids.map { |id| replaced.fetch(id, id) }.uniq)
      end
      # 位置は一意なので、前から順に詰める。
      job.ai_audio_segments.reset
      job.ai_audio_segments.order(:position).each.with_index(1) { |segment, position| segment.update!(position: position) unless segment.position == position }
      attribute_words!(job)
      merged.each { |segment, analyses| rewrite_analysis!(segment, analyses) }
    end

    # 候補の境界をまたぐため素材を決められなかった語は、結合した素材の中に収まれば決まる。
    def attribute_words!(job)
      segments = job.ai_audio_segments.order(:start_ms).pluck(:id, :start_ms, :end_ms)
      job.ai_audio_transcript_words.where(ai_audio_segment_id: nil).select(:id, :start_ms, :bound_start_ms, :bound_end_ms).each do |word|
        segment, attribution = TranscriptWords.attribute(word.attributes.symbolize_keys, segments)
        word.update_columns(ai_audio_segment_id: segment, attribution: attribution) if segment
      end
    end

    def rewrite_analysis!(segment, analyses)
      words = TranscriptWords.display_words(segment).to_a
      analyses.first.update!(transcription: TranscriptWords.text(words), language: words.filter_map(&:language).first,
        transcription_model: analyses.filter_map(&:transcription_model).flat_map { |models| models.split(",") }.uniq.join(",").presence,
        transcribed_at: analyses.filter_map(&:transcribed_at).max)
    end

    def publish(job_id, token, offset, intervals, files)
      validate_files!(intervals, files)
      job = AiAudioJob.find(job_id)
      published = []
      committed = false
      job.with_lock do
        verify_finalizing!(job, token)
        raise WorkerJobs::InvalidOutput unless settled?(job)

        DriveItems::LockPlan.new(organization: job.organization).lock_audio_placement! if job.processing_options&.key?("folder_mode")
        source, destination, folder = authorized_items!(job, lock: true)
        AudioSource.source_path!(source)
        rows = job.ai_audio_segments.order(:position).to_a
        # 確定した区間の、作り終えたものの続きだけを受け取る。応答が届かず送り直された部分は、二重に登録せずに拒む。
        done = rows.count { |segment| segment.drive_item_id != source.id }
        part = rows[done, intervals.size]
        raise WorkerJobs::InvalidOutput unless offset.eql?(done) && part&.map { |segment| [ segment.start_ms, segment.end_ms ] } == intervals

        folder ||= create_output_folder!(job, source, destination) if intervals.any? && job.processing_options&.fetch("folder_mode", nil) != "none"
        DriveItems::StorageQuota.new(job.organization).reserve!(files.sum { |file| file[:tempfile].size }) if intervals.any?
        part.zip(files) do |segment, file|
          item = publish_segment!(job, folder || destination, file, segment.position, published)
          segment.update!(drive_item: item)
          # 解析は候補の間、元音声の版を指していた。以後は素材のファイルの版で変化を見分ける。
          segment.ai_audio_analysis&.update!(source_sha256: item.file_hash)
        end
        yield job, folder, rows
      end
      committed = true
    rescue DriveItems::StorageQuota::Exceeded => error
      fail_for_storage!(job, token, error)
      raise
    ensure
      published&.each { |path| FileUtils.rm_f(path) } unless committed
    end

    # 判断の記録。何を言ったかは監査イベントに含めず、boundary_review（閲覧を記録する画面だけが返す）とモデルへの
    # 送信本文（provider_posts。保持期間の後に消える）に残す。
    def record!(job, payload, failure, candidates, boundaries, groups, model)
      posts = Array(payload["provider_posts"]).first(8).grep(Hash)
        .select { |post| post["destination"].to_s.match?(POST_DESTINATION) && post["body"].is_a?(Hash) }.map { |post| post.slice(*POST_KEYS) }
      audit(job, "provider_post", OPERATION, provider_posts: posts) if posts.any?
      if failure && failure["provider_response"].is_a?(String)
        audit(job, "provider_response", OPERATION, **model.slice("gateway_request_id", "model", "failure_code").symbolize_keys,
          provider_status: failure["provider_status"], provider_response: failure["provider_response"])
      end
      shown = boundaries.select { |boundary| boundary["rule"] != "keep" }
      audit(job, "completed", OPERATION, **model.symbolize_keys, candidate_count: candidates.size, segment_count: groups.size,
        merged_count: candidates.size - groups.size, kept_by_rule: boundaries.select { |boundary| boundary["rule"] == "keep" }.map { |boundary| boundary["reason"] }.tally,
        boundaries: shown.first(AUDIT_BOUNDARIES).map { |boundary| boundary.except("left", "right") })
    end

    def request_id(payload, failure)
      id = payload["gateway_request_id"] || failure&.fetch("gateway_request_id", nil)
      id if id.is_a?(String) && id.match?(UUID)
    end

    def failure_code(failure)
      code = failure["failure_code"]
      code.is_a?(String) && code.match?(CODE) ? code : "decision_failed"
    end

    def audit(job, event, operation, **details)
      AiAuditEvent.create!(organization_id: job.organization_id, actor_user_id: job.organization_membership.user_id, audio_job_id: job.id,
        event: event, operation: operation, details: details.compact)
      Rails.logger.info({ event: "#{operation}.#{event}", organization_id: job.organization_id, audio_job_id: job.id,
        **details.except(:provider_posts, :provider_response, :boundaries).compact }.to_json)
    end

    # 境界の付近の、文字起こしの時刻の確かさと欠け。
    class EdgeTimes
      def initialize(job, segments)
        @segments = segments
        words = job.ai_audio_transcript_words.order(:origin_ms, :position)
          .pluck(:ai_audio_segment_id, :timing, :end_ms, :bound_start_ms, :bound_end_ms)
        @unassigned, assigned = words.partition { |segment_id, *| segment_id.nil? }
        @assigned = assigned.group_by(&:first)
        @missing = TranscriptRecovery.missing_ranges(job)
      end

      # 語の時刻が無い・順序が合わない・境界を越えているとき、本文がどちらの素材のものかは確かでない。
      def uncertain?(index)
        left, right = @segments.values_at(index, index + 1)
        before = @assigned.fetch(left.id, []).last(EDGE_WORDS)
        after = @assigned.fetch(right.id, []).first(EDGE_WORDS)
        (before + after).any? { |_, timing, *| timing != "timed" } || before.any? { |_, _, end_ms, *| end_ms && end_ms > right.start_ms } ||
          @unassigned.any? { |_, _, _, from, to| from < right.start_ms && to > left.end_ms }
      end

      def missing?(index)
        from = @segments[index].end_ms - TranscriptRecovery::NOTICEABLE_MS
        to = @segments[index + 1].start_ms + TranscriptRecovery::NOTICEABLE_MS
        @missing.any? { |start_ms, end_ms| start_ms < to && end_ms > from }
      end
    end
    private_constant :EdgeTimes
  end
end
