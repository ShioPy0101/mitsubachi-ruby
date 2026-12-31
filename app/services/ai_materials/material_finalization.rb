module AiMaterials
  # 一括文字起こしのジョブの素材を、全体補正の後に確定して作る。
  #
  # 無音だけで素材を確定すると、放送の途中の長い間で切れる。そこで分割（WorkerJobs）は区間を候補として受け取るだけにし、
  # 文字起こしの後、全体補正の要求の中で「直前の素材と同じ一続きの放送か」を一緒に尋ねる。
  #   1. offer         … 尋ねる境界を選び、全体補正の入力に添える（CollectionReview#snapshot）
  #   2. settle_reviewed! … 全体補正の答えで候補を結合し、区間を確定する（CollectionReview#apply と同じトランザクション）
  #   3. claim         … Go が、確定した区間を受け取る。全体補正の答えを待てないジョブは、ここで候補のまま確定する
  #   4. append / complete … Go が元音声から作った素材のファイルを、補正で決まった名前で登録し、タグを付ける
  #
  # 文字起こしに送る音声は候補の段階で決まり、ここでは変えない。境界の判断のために、文字起こしのやり直しも、モデルへの
  # 別の要求もしない。確定した区間は boundary_review に残すので、途中で止まっても同じ区間の続きから作る。
  class MaterialFinalization
    include MaterialPublishing

    LEASE = WorkerJobs::LEASE
    OPERATION = "material_boundary".freeze
    # 監査イベントに並べる境界の上限。全件は boundary_review にある。
    AUDIT_BOUNDARIES = 200
    # 記録に残す、境界の前後の文字数。
    EDGE_CHARS = 80
    # 全体補正が動かないまま待つ長さ。理由のある待ちと停滞は Go が見分けて終わらせるので、Go が動いていないときの保険。
    REVIEW_PATIENCE = 1.hour

    # 素材を全体補正の後に作るジョブか。境界を尋ねるのは全体補正なので、行わないジョブは分割と同時に作る。
    # 途中まで受け取った候補は、設定を変えても同じ形で続ける。MITSUBACHI_AI_BOUNDARY_REVIEW=0 で、分割と同時に作る。
    def self.defers?(job)
      return true if job.material_phase == "candidates"

      ENV["MITSUBACHI_AI_BOUNDARY_REVIEW"] != "0" && job.material_phase.nil? && job.batch_transcription? && !job.naming_only? &&
        job.two_stage_collection? && job.processing_options["gemini"] == true && CollectionReview.available? && job.ai_audio_segments.none?
    end

    # 候補のまま全体補正を行える（文字起こしがすべて終わった）ジョブか。
    def self.reviewable?(job)
      job.material_phase == "transcribing" && job.state_running? &&
        !job.ai_audio_transcription_batches.exists?(state: BatchTranscription::UNFINISHED_STATES)
    end

    # 素材を作れるジョブ。
    # - 区間が確定したもの（全体補正の反映の直後と、素材を作る途中で失敗して再試行を待つもの）
    # - 文字起こしが終わり、全体補正の答えを待てないもの。候補のまま確定する。印を付けず、状態から毎回求める。
    #   終わり方が多く、印を付け忘れると素材が作られないため。
    def self.ready
      unfinished = AiAudioTranscriptionBatch.where("ai_audio_transcription_batches.ai_audio_job_id = ai_audio_jobs.id")
        .where(state: BatchTranscription::UNFINISHED_STATES)
      transcribed = AiAudioJob.where(material_phase: "transcribing", state: "running").where(unfinished.arel.exists.not)
      # 全体補正の答えを待つジョブを除く。利用枠の回復待ちは長く続くので待たない。文字起こしに失敗した素材があると
      # 全体補正は始まらない。
      transcribed = transcribed.where(<<~SQL.squish, patience: REVIEW_PATIENCE.ago) if CollectionReview.available?
        NOT EXISTS (SELECT 1 FROM ai_audio_collection_reviews AS review WHERE review.audio_job_id = ai_audio_jobs.id AND (
          (review.state IN ('running', 'applying') AND review.lease_expires_at > :patience) OR
          (review.state = 'waiting' AND COALESCE(review.error_code, '') <> 'quota_waiting'
            AND (review.updated_at > :patience OR EXISTS (SELECT 1 FROM ai_audio_transcription_batches AS moved
              WHERE moved.ai_audio_job_id = ai_audio_jobs.id AND moved.updated_at > :patience))
            AND NOT EXISTS (SELECT 1 FROM ai_audio_segments AS candidate
              LEFT JOIN ai_audio_analyses AS analysis ON analysis.ai_audio_segment_id = candidate.id
              WHERE candidate.ai_audio_job_id = ai_audio_jobs.id AND analysis.transcription_state IS DISTINCT FROM 'succeeded'))))
      SQL
      transcribed.or(AiAudioJob.where(material_phase: "finalizing", state: "queued"))
        .or(AiAudioJob.where(material_phase: "finalizing", state: "running", lease_token: nil))
    end

    # 全体補正に尋ねる境界。まだ区間を確定していないジョブだけが尋ねる。
    #
    # @return [Hash{Integer => Integer}] 直前の候補の続きかを尋ねる区間の ID から、間の無音の長さ（ミリ秒）
    def self.offer(job, segments)
      return {} unless job.material_phase == "transcribing"

      new.boundaries(job, segments).filter_map { |boundary| [ boundary.fetch("segment_id"), boundary["silence_ms"] ] if boundary["asked"] }.to_h
    end

    # @return [Hash, nil] 作る区間と、公開済みの数
    def claim
      10.times do
        result = AiAudioJob.transaction do
          job = self.class.ready.order(:id).lock("FOR UPDATE OF ai_audio_jobs SKIP LOCKED").first
          next :empty unless job
          # 候補を選んでからロックするまでに、文字起こしの再試行や全体補正が始まっていることがある。
          CollectionReview.hold(job.id)
          next unless self.class.ready.exists?(job.id)

          begin
            source, = authorized_items!(job)
            source_path = AudioSource.source_path!(source)
          rescue ActiveRecord::RecordNotFound, AudioSource::Unsupported, AudioSource::TooLarge, BrowserVad::Invalid, WorkerJobs::NotAuthorized
            job.update!(state: "failed", material_phase: "finalizing", split_stage: nil, error_code: "source_unavailable")
            audit(job, "failed", "split", reason: "source_unavailable", stage: "materials")
            next
          end
          settle!(job, fallback: fallback_reason(job)) unless settled?(job)
          job.update!(state: "running", material_phase: "finalizing", split_stage: "generating", error_code: nil,
            lease_token: SecureRandom.uuid, lease_expires_at: LEASE.from_now)
          { id: job.id, organization_id: job.organization_id, source_path: source_path, lease_token: job.lease_token,
            bitrate_kbps: ProcessingOptions::DEFAULTS.merge(job.processing_options || {}).fetch("bitrate_kbps"), **materials(job) }
        end
        return if result == :empty
        return result if result
      end
      nil
    end

    # 全体補正の答えで区間を確定し、素材を作れる状態にする。補正した本文は候補ごとに反映し終えていること。
    # 呼び出し側（CollectionReview#apply）がジョブをロックしている。
    #
    # @param offered [Set<Integer>] 尋ねた区間の ID（保存した入力から。尋ねていない答えは使わない）
    # @param edits [Hash{Integer => Hash}] 区間の ID から、全体補正の結果
    def settle_reviewed!(job, offered:, edits:)
      settle!(job, offered: offered, edits: edits)
      # リースを持たない running は、claim が受け取る。
      job.update!(material_phase: "finalizing", split_stage: "generating")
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
        # 反映のときには付ける先のファイルが無かったタグと、まだ動かせなかった保存先。結合した素材には、元の候補すべての答えを使う。
        owners = job.boundary_review["members"].to_h.flat_map { |id, members| members.map { |member| [ member, Integer(id) ] } }.to_h
        files_by_id = rows.index_by(&:id).transform_values(&:drive_item)
        items = owners.transform_values { |id| files_by_id.fetch(id) }.reverse_merge(files_by_id)
        audit(job, "completed", "material_publish", segment_count: rows.size, material_count: rows.size,
          material_ms: rows.sum { |segment| segment.end_ms - segment.start_ms }, **metrics.slice(:encode_ms),
          **CollectionReview.assign_tags!(job, items), **CollectionReview.place!(job, items))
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

    # 候補の境界ごとの、尋ねるかどうかと、その理由。
    def boundaries(job, segments)
      sides = segments.map do |segment|
        analysis = segment.ai_audio_analysis
        MaterialBoundaries::Side.new(start_ms: segment.start_ms, end_ms: segment.end_ms, text: analysis&.transcription.to_s.strip,
          transcribed: analysis&.transcription_state == "succeeded")
      end
      missing = TranscriptRecovery.missing_ranges(job)
      segments.each_cons(2).with_index.map do |(left, right), index|
        withheld = MaterialBoundaries.withheld(*sides[index, 2], may_continue: right.may_continue == true, missing: missing?(missing, left, right))
        { "id" => index + 1, "segment_id" => right.id, "silence_ms" => right.silence_before_ms, "asked" => withheld.nil?, "reason" => withheld,
          "left" => sides[index].text.last(EDGE_CHARS), "right" => sides[index + 1].text.first(EDGE_CHARS) }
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

    # どちらかの素材に文字起こしの欠けがあれば、境界から離れていても尋ねない。欠けた素材の本文では、放送がどこで
    # 終わったかを確かめられない。素材の中の欠けは、画面とモデルに「欠けている」と示すもの（TranscriptRecovery.missing?）を
    # 数え、境界の付近はそれより短い欠けも数える。
    def missing?(missing, left, right)
      return true if [ left, right ].any? { |segment| TranscriptRecovery.missing?(segment, missing) }

      from = left.end_ms - TranscriptRecovery::NOTICEABLE_MS
      to = right.start_ms + TranscriptRecovery::NOTICEABLE_MS
      missing.any? { |start_ms, end_ms| start_ms < to && end_ms > from }
    end

    # 全体補正の答えを待たずに確定する理由。
    def fallback_reason(job)
      review = CollectionReview.status(job.id)
      return "review_unavailable" unless review
      return "review_failed" if review["state"] == "failed"
      return "review_quota_waiting" if review["error_code"] == "quota_waiting"
      return "transcription_unavailable" if AiAudioAnalysis.where(ai_audio_segment_id: job.ai_audio_segments.select(:id)).where.not(transcription_state: "succeeded").exists?

      "review_stalled"
    end

    # 区間を確定し、候補の行を結合して、判断の記録を残す。
    #
    # fallback … 答えなしで確定する理由。指定すると、尋ねる条件を満たす境界もすべて維持する
    def settle!(job, offered: Set.new, edits: {}, fallback: nil)
      segments = job.ai_audio_segments.order(:position).includes(:ai_audio_analysis).to_a
      intervals = segments.map { |segment| [ segment.start_ms, segment.end_ms ] }
      boundaries = boundaries(job, segments).map { |boundary| boundary.merge(resolve(boundary, offered, edits, fallback)) }
      groups, refused = MaterialBoundaries.group(intervals, boundaries.map { |boundary| boundary["result"] == "merge" })
      refused.each { |index| boundaries[index].merge!("result" => "keep", "reason" => "over_limit") }
      members = groups.select { |group| group.size > 1 }.to_h { |group| [ segments[group.first].id, segments.values_at(*group).map(&:id) ] }
      merge_segments!(job, segments, groups, edits) if members.any?
      job.update!(boundary_review: { "version" => 2, "candidates" => intervals, "boundaries" => boundaries, "members" => members,
        "decision" => { "decided_by" => fallback ? "fallback" : "collection_review", "reason" => fallback,
          "asked" => boundaries.count { |boundary| boundary["asked"] } }.compact,
        "decided_at" => Time.current.utc.iso8601, "segments" => groups.map { |group| [ intervals[group.first].first, intervals[group.last].last ] } })
      record!(job, intervals, boundaries, groups)
    end

    # result … 採用した結果、reason … その理由、continues_previous … 全体補正の答え（無ければ項目ごと省く）
    def resolve(boundary, offered, edits, fallback)
      return { "result" => "keep" } unless boundary["asked"]
      return { "result" => "keep", "reason" => fallback } if fallback

      answer = edits[boundary["segment_id"]]&.fetch("continues_previous", nil)
      # 入力を作った後に条件が変わった境界と、true・false 以外の値は、答えが無いものとして維持に倒す。
      return { "result" => "keep", "reason" => "unanswered" } unless offered.include?(boundary["segment_id"]) && [ true, false ].include?(answer)

      { "result" => answer ? "merge" : "keep", "reason" => answer ? "continues" : "separate", "continues_previous" => answer }
    end

    # 候補の行を組ごとに先頭の1行にまとめる。文字起こし・補正・利用量は候補ごとに記録されているので、作り直さずに
    # 付け替える。利用量の行は合計せず（音声時間も、確保・消費の状態も変えない）、元の解析を merged_from_id に残す。
    def merge_segments!(job, segments, groups, edits)
      replaced = {}
      merged = groups.select { |group| group.size > 1 }.map do |group|
        first, *rest = members = segments.values_at(*group)
        rest.each { |segment| replaced[segment.id] = first.id }
        ranges = TranscriptWords.merge_ranges(members.flat_map do |segment|
          RecognitionRanges.for(segment).map { |range| range.map { |ms| ms + segment.start_ms - first.start_ms } }
        end)
        analyses = members.map(&:ai_audio_analysis)
        names = joined_names(members, segments, group.first, edits)
        AiAudioTranscriptWord.where(ai_audio_segment_id: rest.map(&:id)).update_all(ai_audio_segment_id: first.id)
        AiAudioAnalysisUsage.where(ai_audio_analysis_id: analyses.drop(1).map(&:id)).update_all(
          [ "merged_from_id = COALESCE(merged_from_id, ai_audio_analysis_id), ai_audio_analysis_id = ?", analyses.first.id ])
        AiAudioAnalysis.where(id: analyses.drop(1).map(&:id)).delete_all
        AiAudioSegment.where(id: rest.map(&:id)).delete_all
        first.update!(end_ms: rest.last.end_ms, recognition_ranges: ranges)
        [ first, analyses, names ]
      end
      job.ai_audio_transcription_batches.where("segment_ids && ARRAY[?]::bigint[]", replaced.keys).each do |batch|
        batch.update!(segment_ids: batch.segment_ids.map { |id| replaced.fetch(id, id) }.uniq)
      end
      # 位置は一意なので、前から順に詰める。
      job.ai_audio_segments.reset
      job.ai_audio_segments.order(:position).each.with_index(1) { |segment, position| segment.update!(position: position) unless segment.position == position }
      attribute_words!(job)
      merged.each { |segment, analyses, names| rewrite_analysis!(segment, analyses, names) }
    end

    # 結合した素材全体の題名と要約。全体補正は、続きの素材に「放送の先頭からその素材まで」の分を返している。
    # 長さの上限で放送の途中から始まる素材になったときは、範囲が合わないので使わない。
    def joined_names(members, segments, start, edits)
      return {} if start.positive? && edits.dig(segments[start].id, "continues_previous") == true

      edits.fetch(members.last.id, {}).slice("joined_title", "joined_summary").select { |_, value| value.is_a?(String) && value.present? }
    end

    # 候補の境界をまたぐため素材を決められなかった語は、結合した素材の中に収まれば決まる。
    def attribute_words!(job)
      segments = job.ai_audio_segments.order(:start_ms).pluck(:id, :start_ms, :end_ms)
      job.ai_audio_transcript_words.where(ai_audio_segment_id: nil).select(:id, :start_ms, :bound_start_ms, :bound_end_ms).each do |word|
        segment, attribution = TranscriptWords.attribute(word.attributes.symbolize_keys, segments)
        word.update_columns(ai_audio_segment_id: segment, attribution: attribution) if segment
      end
    end

    def rewrite_analysis!(segment, analyses, names)
      words = TranscriptWords.display_words(segment).to_a
      first = analyses.first
      models = [ analyses.map(&:text_model_transcription), analyses.map(&:transcription) ]
      first.update!(transcription: TranscriptWords.text(words), language: words.filter_map(&:language).first,
        transcription_model: analyses.filter_map(&:transcription_model).flat_map { |model| model.split(",") }.uniq.join(",").presence,
        transcribed_at: analyses.filter_map(&:transcribed_at).max,
        text_model_transcription: (TranscriptWords.join(models.transpose.map { |text, raw| text || raw.to_s }) if models.first.any?),
        summary: joined_summary(analyses.map { |analysis| analysis.summary || {} }, names),
        summary_model: analyses.filter_map(&:summary_model).first)
    end

    # 補正した本文と整形文は候補の順につなぐ。題名と要約は全体の分を使い、無ければ候補の分で補う。
    def joined_summary(summaries, names)
      text = ->(key) { TranscriptWords.join(summaries.filter_map { |summary| summary[key].presence }) }
      terms = ->(key) { summaries.flat_map { |summary| Array(summary[key]) }.uniq }
      { summary: names["joined_summary"] || summaries.filter_map { |summary| summary["summary"].presence }.join("\n"),
        formatted_transcription: text.("formatted_transcription"), corrected_transcription: text.("corrected_transcription"),
        correction_status: summaries.all? { |summary| summary["correction_status"] == "applied" } ? "applied" : "not_applied",
        filename_title: names["joined_title"] || summaries.filter_map { |summary| summary["filename_title"].presence }.first,
        category: summaries.filter_map { |summary| summary["category"].presence }.first.to_s, keywords: terms.("keywords"), entities: terms.("entities") }
    end

    # 登録する素材の題名。全体補正を反映していない（候補のまま確定した）ジョブと、名前を維持するジョブでは仮の名前にする。
    def title_of(job, segment)
      segment.ai_audio_analysis&.summary&.fetch("filename_title", nil).presence unless job.keep_names?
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

        folder ||= create_output_folder!(job, source, destination) if intervals.any? && !job.folderless?
        DriveItems::StorageQuota.new(job.organization).reserve!(files.sum { |file| file[:tempfile].size }) if intervals.any?
        part.zip(files) do |segment, file|
          item = publish_segment!(job, folder || destination, file, segment.position, published, title: title_of(job, segment))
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

    # 判断の記録。何を言ったかは監査イベントに含めず、boundary_review（閲覧を記録する画面だけが返す）に残す。
    def record!(job, candidates, boundaries, groups)
      shown, others = boundaries.partition { |boundary| boundary["asked"] }
      audit(job, "completed", OPERATION, **job.boundary_review.fetch("decision").symbolize_keys, candidate_count: candidates.size,
        segment_count: groups.size, merged_count: candidates.size - groups.size, not_asked: others.pluck("reason").tally,
        boundaries: shown.first(AUDIT_BOUNDARIES).map { |boundary| boundary.except("left", "right") })
    end

    def audit(job, event, operation, **details)
      AiAuditEvent.create!(organization_id: job.organization_id, actor_user_id: job.organization_membership.user_id, audio_job_id: job.id,
        event: event, operation: operation, details: details.compact)
      Rails.logger.info({ event: "#{operation}.#{event}", organization_id: job.organization_id, audio_job_id: job.id,
        **details.except(:boundaries).compact }.to_json)
    end
  end
end
