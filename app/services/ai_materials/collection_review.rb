module AiMaterials
  class CollectionReview
    class Unavailable < StandardError; end
    # The materials changed after the review read them: the plan is stale.
    class SourceChanged < Unavailable; end
    # 素材のファイルを作っている途中。少し待てば読める。
    class NotReady < StandardError; end
    class InvalidOutput < StandardError; end

    TABLE = "ai_audio_collection_reviews"

    # 進捗の表示に使う状態。stage_progress は Go の再開用のチェックポイントで、段階が終わったかだけを読む。
    # 途中の本文や名前は、確定（succeeded）するまでどこにも返さない。
    #   text_completed: 文章補正・内容整理が終わった。
    #   station_names: 駅名などの固有名詞補正の結果。終わるまで nil、行わなければ（対象の駅名がない、ポリシーで無効）skipped。
    def self.status(job_id)
      return unless available?

      connection.select_one(<<~SQL, "AI collection status", [ job_id_bind(job_id) ])
        SELECT state, error_code,
          CASE WHEN state = 'waiting' AND error_code = 'quota_waiting' THEN to_jsonb(review)->>'next_attempt_at' END AS resumes_at,
          COALESCE((to_jsonb(review)->'stage_progress'->'text'->>'complete')::boolean, false) AS text_completed,
          CASE WHEN jsonb_typeof(to_jsonb(review)->'stage_progress'->'stations') = 'object' THEN
            CASE WHEN to_jsonb(review)->'stage_progress'->'stations'->>'skipped' IN ('disabled', 'no_station_names', 'no_candidates')
              THEN 'skipped' ELSE 'completed' END
          END AS station_names
        FROM ai_audio_collection_reviews AS review WHERE audio_job_id = $1
      SQL
    end

    def self.pending_drive_item_ids(organization_id, file_ids)
      return Set.new if file_ids.empty? || !available?

      AiAudioSegment.materialized
        .joins("INNER JOIN #{TABLE} ON #{TABLE}.audio_job_id = ai_audio_jobs.id")
        .where(drive_item_id: file_ids, ai_audio_jobs: { organization_id: organization_id })
        .where(TABLE => { state: %w[waiting running applying failed] })
        .pluck(:drive_item_id).to_set
    end

    # 全体補正がまだ終わっていない（結果が本文に入っていない）録音を除く。失敗した補正は、
    # やり直すまで本文が変わらないので除かない。
    def self.without_unfinished(jobs)
      return jobs unless available?

      jobs.where("NOT EXISTS (SELECT 1 FROM #{TABLE} AS review WHERE review.audio_job_id = ai_audio_jobs.id " \
        "AND review.state IN ('waiting', 'running', 'applying'))")
    end

    # 結合した素材では、結果の本文は元の候補ごとに分かれている。つないだ本文は、反映のときに素材の補正結果にしてある。
    def self.final_texts(job_id)
      return {} unless job_id && available?

      result = connection.select_value(<<~SQL, "AI collection result", [ job_id_bind(job_id) ])
        SELECT result::text FROM ai_audio_collection_reviews
        WHERE audio_job_id = $1 AND state = 'succeeded'
      SQL
      return {} unless result

      texts = JSON.parse(result).fetch("items").to_h { |item| [ item.fetch("id"), item["text"] ] }
      joined = AiAudioJob.where(id: job_id).pick(Arel.sql("boundary_review->'members'")).to_h.select { |_, members| members.any? { |id| texts[id] } }
      return texts if joined.empty?

      texts.merge(AiAudioAnalysis.where(ai_audio_segment_id: joined.keys).pluck(:ai_audio_segment_id, Arel.sql("summary->>'corrected_transcription'")).to_h)
    end

    # 素材を候補のまま確定する間、Go が全体補正を始めないようにする（始まっていれば、その状態が見えるまで待つ）。
    def self.hold(job_id)
      return unless available?

      connection.select_value("SELECT 1 FROM ai_audio_collection_reviews WHERE audio_job_id = $1 FOR UPDATE", "Hold AI collection review", [ job_id_bind(job_id) ])
    end

    # 反映のときに素材のファイルが無かったジョブに、ファイルができてからタグを付ける。反映していなければ何もしない
    # （後で反映するときに付く）。
    #
    # @param items [Hash{Integer => DriveItem}] 補正を尋ねた区間の ID から、そのファイル
    # @return [Hash] 監査に残す件数
    def self.assign_tags!(job, items)
      return {} unless available?

      offered, selected = applied_values(job, "tags", "tags")
      AutoTagging.new(job).apply!(offered: offered, selected: selected, items: items)
    end

    # assign_tags! と同じく、ファイルができてから、選ばれた保存先へ移す。反映していなければ元音声の隣に置いたままにし、
    # 後で反映するときに移す。
    def self.place!(job, items)
      return {} unless job.places_by_content? && status(job.id)&.fetch("state") == "succeeded"

      offered, selected = applied_values(job, "placement", "placements")
      AutoPlacement.new(job).apply!(offered: offered, selected: selected, items: items)
    end

    # 反映を終えた入力と案から、それぞれ1項目を読む。
    def self.applied_values(job, input_key, result_key)
      values = connection.select_rows("SELECT input->#{connection.quote(input_key)}, result->#{connection.quote(result_key)} " \
        "FROM #{TABLE} WHERE audio_job_id = #{job.id} AND state = 'succeeded'").first
      Array(values).map { |value| value.is_a?(String) ? JSON.parse(value) : value }
    end
    private_class_method :applied_values

    # 確定した結果が、意思決定モデルの判断を経たものか。経ていなければ、文章生成モデルの結果がそのまま最終結果である。
    def self.proper_nouns_decided?(job_id)
      return false unless available?

      connection.select_value(<<~SQL, "AI proper noun decision", [ job_id_bind(job_id) ]) == true
        SELECT COALESCE((result->>'proper_nouns_decided')::boolean, false) FROM ai_audio_collection_reviews
        WHERE audio_job_id = $1 AND state = 'succeeded'
      SQL
    end

    def self.document_summary(job_id)
      return unless available?

      connection.select_value(<<~SQL, "AI document summary", [ job_id_bind(job_id) ]).presence
        SELECT result->>'document_summary' FROM ai_audio_collection_reviews
        WHERE audio_job_id = $1 AND state = 'succeeded'
      SQL
    end

    def self.enqueue(job)
      return unless available?

      connection.select_value("SELECT enqueue_ai_audio_collection_review($1)", "Queue AI collection review", [ job_id_bind(job.id) ])
    end

    def self.retry(job)
      return false unless available?

      job.with_lock(requires_new: true) do
        SubmissionQuota.readmit!(job)
        next false unless connection.select_value("SELECT retry_ai_audio_collection_review($1)", "Retry AI collection review", [ job_id_bind(job.id) ]) == true

        if job.two_stage_collection?
          if ProcessingOptions.permits?(job, "transcription")
            failed_segments = job.ai_audio_segments.joins(:ai_audio_analysis)
              .where(ai_audio_analyses: { transcription_state: "failed" }).order(:id)
            failed_segments.each { |segment| SegmentAnalyses.new.enqueue(segment, "transcription", correct_transcription: true) }
          end
          analyses = AiAudioAnalysis.where(ai_audio_segment_id: job.ai_audio_segments.select(:id),
            summary_state: "failed", error_code: [ "collection_review_failed", QuotaWaitCancel::CODE ]).order(:id).lock
          analyses.each do |analysis|
            next unless analysis.transcription_state == "succeeded" && analysis.transcription.present?

            if analysis.ai_audio_analysis_usages.attempts("summary").count >= SegmentAnalyses::MAX_ATTEMPTS
              raise SegmentAnalyses::Rejected, "解析の再試行上限に達しました"
            end

            begin
              UsageBudget.new.reserve!(analysis, "summary")
              # Preserve the content revision used by already saved collection checkpoints.
              analysis.update_columns(summary_state: "queued", error_code: nil, allocation_wait: false)
            rescue UsageBudget::Limit => error
              raise unless error.recoverable?

              # Reserved when the review reads it, once the allocation recovers.
              analysis.update_columns(summary_state: "queued", error_code: "quota_waiting", available_at: error.recovers_at,
                allocation_wait: true)
            end
          end
        end
        true
      end
    end

    # 利用枠の回復待ちだけを取り消す（Go の関数で、表は書かない）。
    # Go の migration より先に Rails が出ても失敗させない。
    def self.cancel_quota_wait(job_id)
      return false unless available?
      return false unless connection.select_value("SELECT to_regprocedure('cancel_ai_audio_collection_quota_wait(bigint)') IS NOT NULL")

      connection.select_value("SELECT cancel_ai_audio_collection_quota_wait($1)", "Cancel AI collection quota wait",
        [ job_id_bind(job_id) ]) == true
    end

    # 利用枠待ちの取り消しで止めた全体補正を、前段の再開に合わせて待機に戻す。
    def self.resume_cancelled(job_id)
      return false unless status(job_id)&.fetch("error_code", nil) == "review_cancelled"

      connection.select_value("SELECT retry_ai_audio_collection_review($1)", "Resume AI collection review", [ job_id_bind(job_id) ]) == true
    end

    def self.available?
      connection.data_source_exists?(TABLE)
    end

    def self.two_stage_available?
      available? && connection.column_exists?(TABLE, :stage_progress)
    end

    def self.job_id_bind(job_id)
      ActiveRecord::Relation::QueryAttribute.new("audio_job_id", Integer(job_id), ActiveRecord::Type::Integer.new(limit: 8))
    end
    private_class_method :job_id_bind

    def self.connection
      ApplicationRecord.connection
    end

    def input(id, token)
      rejected_analysis = nil
      with_review(id, token, "running") do |job, _review|
        reserve_waiting_summaries!(job) if job.two_stage_collection?
        data = snapshot(job)
        if job.two_stage_collection?
          data.fetch(:analyses).each_value do |analysis|
            usage = analysis.ai_audio_analysis_usages.find_by(operation: "summary", state: "reserved")
            next unless usage

            rejected_analysis = analysis
            UsageBudget.new.admit!(usage)
          end
        end
        input = data.fetch(:input)
        # snapshot には含めない。ほかの人がタグやフォルダ、命名の設定を変えただけで、補正の結果を古いものとして捨てないため。
        input = input.merge(NamingExamples.for_input(job))
        input = input.merge(tags: AutoTagging.new(job).offered) if AutoTagging.enabled?(job)
        AutoPlacement.enabled?(job) ? input.merge(placement: AutoPlacement.new(job).offered) : input
      end
    rescue UsageBudget::Limit => error
      # A refusal that recovers makes the review wait; the worker schedules it.
      AnalysisLog.record(rejected_analysis, "usage_rejected", "summary", reason: "analysis_limit", **error.details) if rejected_analysis && !error.recoverable?
      raise
    end

    def apply(id, token)
      with_review(id, token, "applying") do |job, review|
        DriveItems::LockPlan.new(organization: job.organization).lock_audio_placement! if job.processing_options.key?("folder_mode")
        data = snapshot(job)
        saved = JSON.parse(review.fetch("input"))
        raise SourceChanged unless saved.fetch("snapshot") == data.dig(:input, :snapshot)

        plan = JSON.parse(review.fetch("result"))
        edits = plan.fetch("items").index_by { |edit| edit.fetch("id") }
        raise InvalidOutput unless edits.size == data[:segments].size && plan["items"].size == edits.size

        if job.naming_only?
          apply_source_name!(job, token, data, saved, plan, edits)
          next
        end
        # 素材のファイルはまだ無い。補正した本文を候補に反映してから、答えに従って区間を確定する。
        pending = job.materials_pending?

        renamed_count = 0
        # 名前の案があったか、案を使ったかの記録。反映が済んだことと、名前が付いたことは別なので分けて残す。
        naming = {}
        titles = []
        data[:segments].each do |segment, item|
          edit = edits.fetch(segment.id) { raise InvalidOutput }
          analysis = data.fetch(:analyses).fetch(segment.id)
          save_organized_analysis!(analysis, edit) if job.two_stage_collection?
          TranscriptCorrections.correct!(analysis, edit["text"], changes: edit["changes"], breaks: edit["breaks"])
          next if pending

          title = job.keep_names? ? nil : clean_name(edit.fetch("title", nil))
          titles << title
          next if title.nil? || title == item.name.sub(/\A\d{3}[-_](?=.)/, "")

          name = format("%03d-%s", segment.position, title)
          siblings = job.organization.drive_items.active.where(parent_id: item.parent_id, extension: item.extension).where.not(id: item.id)
          item.update!(name: available_folder_name(siblings, name))
          renamed_count += 1
        end
        if pending
          offered = saved.fetch("items").filter_map { |before| before["id"] if before["may_continue"] == true }.to_set
          MaterialFinalization.new.settle_reviewed!(job, offered: offered, edits: edits)
          # 名前は素材を登録するときに付く。案と同じ名前の素材はまだ無いので、案の数だけ変わる。
          titles = job.keep_names? ? [] : job.ai_audio_segments.reload.includes(:ai_audio_analysis).map { |segment| segment.ai_audio_analysis.summary&.fetch("filename_title", nil).presence }
          renamed_count = titles.compact.size
        end
        TranscriptSentences.rebuild!(job)
        unless job.keep_names?
          proposed = titles.compact.size
          naming[:materials] = { total: titles.size, proposed: proposed, renamed: renamed_count, same: proposed - renamed_count }
        end

        source = data.fetch(:source)
        output = data.fetch(:folder)
        previous_folder = [ output&.name, output&.parent_id ]
        if job.processing_options.key?("folder_mode")
          naming.merge!(apply_requested_names!(job, source, output, plan))
        else
          folder_title = job.keep_names? ? nil : clean_name(plan.fetch("folder_title"))
          name = folder_title || output.name
          parent = output.parent_id
          selected = plan["destination_id"]
          if selected && saved.fetch("destinations", []).any? { |entry| entry["id"] == selected } &&
              destination_candidates(job, selected: selected).any?
            parent = selected
          end
          siblings = job.organization.drive_items.active.directory.where.not(id: output.id)
          if folder_title
            # The segment titles can omit context only when the proposed folder name is applied.
            name = available_folder_name(siblings.where(parent_id: parent), name)
          elsif siblings.exists?(parent_id: parent, name: name)
            parent = output.parent_id
          end
          output.update!(parent_id: parent, name: name)
          naming[:folder] = name_outcome(folder_title, previous_folder[0], output.name) unless job.keep_names?
        end
        finished = self.class.connection.select_value("SELECT finish_ai_audio_collection_apply(#{job.id}, #{self.class.connection.quote(token)})")
        raise Unavailable unless finished == true

        corrected_count = saved.fetch("items").count do |before|
          revised = edits.fetch(before.fetch("id"))["text"]
          revised.present? && revised != (before["corrected"].presence || before["raw"])
        end
        # ファイルができる前なら、タグは素材を登録し終えたときに付ける（MaterialFinalization#complete）。
        tagging = pending ? {} : { **assign_tags!(job, data, saved, plan), **place!(job, data, saved, plan) }
        AiAuditEvent.create!(
          organization_id: job.organization_id, actor_user_id: job.organization_membership.user_id,
          audio_job_id: job.id, event: "completed", operation: "collection_review",
          details: { source_id: source.id, output_folder_id: output&.id, segment_count: pending ? job.ai_audio_segments.size : edits.size,
            corrected_count: corrected_count, renamed_count: renamed_count,
            folder_renamed: output&.name != previous_folder[0], folder_moved: output&.parent_id != previous_folder[1], naming: naming.presence, **tagging,
            **(job.keep_names? ? { keep_names: true } : {}) }.compact
        )
      end
    rescue Unavailable
      withhold_withdrawn!(id)
      raise
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotUnique, KeyError, TypeError
      raise InvalidOutput
    end

    private

    # 補正の結果が出た後に利用者が取り下げた素材は、システム起因の失敗と区別して利用枠を返さない。この後で Go が
    # 予約を unknown にするが、Go は理由を区別しないので、反映を拒んだ時点（取り消した transaction の外）で印を付ける。
    def withhold_withdrawn!(id)
      AiAudioAnalysisUsage.where(operation: "summary", state: "reserved").joins(ai_audio_analysis: { ai_audio_segment: :ai_audio_job })
        .where(ai_audio_jobs: { id: id }).includes(:organization, ai_audio_analysis: :ai_audio_segment).each do |usage|
        analysis = usage.ai_audio_analysis
        next unless AudioSource.withdrawn?(usage.organization, analysis.ai_audio_segment.drive_item_id, analysis.source_sha256)

        usage.update!(refund_on_failure: false)
      end
    end

    def with_review(id, token, state)
      raise Unavailable unless self.class.available? && token.is_a?(String) && token.match?(/\A[0-9a-f]{64}\z/)

      job = AiAudioJob.find(id)
      job.with_lock(requires_new: true) do
        connection = self.class.connection
        review = connection.select_one(<<~SQL)
          SELECT input::text AS input, result::text AS result
          FROM #{TABLE}
          WHERE audio_job_id = #{job.id} AND state = #{connection.quote(state)}
            AND lease_token = #{connection.quote(token)} AND lease_expires_at > CURRENT_TIMESTAMP
          FOR UPDATE
        SQL
        raise NotReady if review && state == "running" && job.state_running? && job.material_phase == "finalizing"

        membership = job.organization_membership
        policy = AccessPolicy.new(user: membership.user, organization: job.organization)
        unless review && (job.state_completed? || MaterialFinalization.reviewable?(job)) && job.processing_options&.fetch("gemini") &&
            membership.active? && membership.organization_id == job.organization_id &&
            policy.enabled? && ProcessingOptions.permits?(job, "summary")
          raise Unavailable
        end

        yield job, review
      end
    end

    # Summaries that waited for the organization's allocation are reserved
    # when the review reads them. A refusal rolls back with the review.
    def reserve_waiting_summaries!(job)
      waiting = AiAudioAnalysis.where(ai_audio_segment_id: job.ai_audio_segments.select(:id), summary_state: "queued")
        .where.not(id: AiAudioAnalysisUsage.where(operation: "summary", state: "reserved").select(:ai_audio_analysis_id))
        .order(:id).lock
      waiting.each do |analysis|
        UsageBudget.new.reserve!(analysis, "summary")
        analysis.update_columns(error_code: nil, available_at: nil, allocation_wait: false) if analysis.error_code == "quota_waiting"
      end
    end

    def snapshot(job)
      segments = job.ai_audio_segments.order(:position).includes(:ai_audio_analysis).to_a
      analyses = AiAudioAnalysis.where(ai_audio_segment_id: segments.map(&:id)).order(:id).lock.index_by(&:ai_audio_segment_id)
      naming_only = job.naming_only?
      # 候補の区間は、素材のファイルを作るまで元ファイルの範囲を指す。
      pending = job.materials_pending?
      offered = MaterialFinalization.offer(job, segments)
      ids = [ job.source_id, job.output_folder_id, *segments.map(&:drive_item_id) ].compact
      items = job.organization.drive_items.active.where(id: ids).order(:id).lock.index_by(&:id)
      source = items.fetch(job.source_id) { raise Unavailable }
      # 命名のみは出力フォルダを持たず、どの区間も元ファイルの範囲を指す。
      folder = items.fetch(job.output_folder_id) { raise Unavailable } if job.output_folder_id
      raise Unavailable unless source.file? && (folder&.directory? || naming_only || job.folderless?) && segments.any?

      if job.processing_options.key?("folder_mode") && source.parent_id != (folder&.id || job.destination_id)
        raise Unavailable
      end

      missing = TranscriptRecovery.missing_ranges(job)
      identity = [ source, folder ].compact.map { |item| item.attributes.slice("id", "parent_id", "name", "extension", "updated_at") }
      records = segments.map do |segment|
        item = items.fetch(segment.drive_item_id) { raise Unavailable }
        analysis = analyses[segment.id]
        material = naming_only || pending ? item.id == source.id : item.extension == "mp3" && item.parent_id == (folder&.id || job.destination_id)
        unless item.file? && material &&
            analysis&.transcription_state == "succeeded" && item.file_hash == analysis.source_sha256 &&
            !analysis.invalid_browser_transcript? &&
            (analysis.transcription.blank? || analysis.summary_state == "succeeded" ||
              (job.two_stage_collection? && analysis.summary_state == "queued" &&
                analysis.ai_audio_analysis_usages.exists?(operation: "summary", state: "reserved")))
          raise Unavailable
        end

        identity << [ item.id, item.name, item.updated_at, analysis.updated_at, item.file_hash ]
        {
          id: segment.id, position: segment.position, start_ms: segment.start_ms, end_ms: segment.end_ms,
          filename: pending ? "#{AiAudioSegment.provisional_name(segment.position)}.mp3" : item.filename, raw: analysis.transcription.to_s,
          # The material's words, which the review may mark as sentence starts (bounded like the Gateway input).
          units: TranscriptWords.display_words(segment).limit(1001).pluck(:text).then { |units| units.size <= 1000 ? units : nil },
          corrected: analysis.summary&.fetch("corrected_transcription", nil),
          formatted: analysis.summary&.fetch("summary", nil),
          proposed_filename: analysis.summary&.fetch("filename_title", nil),
          entities: analysis.summary&.fetch("entities", []) || [],
          # 欠けた発話をモデルに補わせないための印。欠けの無い素材では項目ごと省き、これまでの入力（と snapshot）を変えない。
          **(TranscriptRecovery.missing?(segment, missing) ? { transcript_missing: true } : {}),
          # 直前の素材と同じ一続きの放送かを尋ねる境界。
          **(offered.key?(segment.id) ? { may_continue: true, silence_ms: offered[segment.id] } : {})
        }
      end
      # 命名のみでは、録音全体に提案された名前（folder_title）を元ファイルの名前にする。
      input = {
        source_filename: source.filename, folder_name: folder&.name || source.name, items: records,
        snapshot: Digest::SHA256.hexdigest([ identity, records ].to_json)
      }
      input[:destinations] = destination_candidates(job) if job.processing_options["routing"]
      input[:content_key] = content_key(input, segments, items) if job.material_phase
      { input: input, source: source, folder: folder, analyses: analyses, segments: segments.to_h { |segment| [ segment, items.fetch(segment.drive_item_id) ] } }
    end

    # 補正が利用枠を待つ間に素材のファイルができると snapshot は変わるが、補正が読む内容は変わらない。Go は、これが
    # 同じなら保存済みの結果の続きから進め、同じ素材をモデルに送り直さない。
    #
    # モデルに渡す入力のすべて（語、録音名、フォルダ名、振り分け先の候補を含む）から求め、ファイルができたことだけで
    # 変わるものを除く。後から入力に加えた項目も自動で含まれるので、除くものだけをここで決める。
    # - snapshot と、ファイルができた後は尋ねない境界の印
    # - 分割が付けた仮の素材名。利用者が付けた名前は残すので、変えれば補正し直す
    # タグと保存先の候補は snapshot と同じく含めない（#input が後から加える）。
    def content_key(input, segments, items)
      records = input.fetch(:items).zip(segments).map do |record, segment|
        provisional = /(\A|_)#{Regexp.escape(AiAudioSegment.provisional_name(segment.position))}(（\d+）)?\z/
        item = items.fetch(segment.drive_item_id)
        unnamed = item.id == segment.ai_audio_job.source_id || item.name.match?(provisional)
        record.except(:may_continue, :silence_ms, *(:filename if unnamed))
      end
      Digest::SHA256.hexdigest(input.except(:snapshot, :items).merge(items: records).to_json)
    end

    # 命名のみ：区間ごとの補正結果は保存し、元ファイルは移動・分割せず名前（拡張子は残す）だけを変える。
    def apply_source_name!(job, token, data, saved, plan, edits)
      data[:segments].each_key do |segment|
        edit = edits.fetch(segment.id) { raise InvalidOutput }
        analysis = data.fetch(:analyses).fetch(segment.id)
        save_organized_analysis!(analysis, edit) if job.two_stage_collection?
        TranscriptCorrections.correct!(analysis, edit["text"], changes: edit["changes"], breaks: edit["breaks"])
      end
      TranscriptSentences.rebuild!(job)
      source = data.fetch(:source)
      previous = source.name
      title = job.keep_names? ? nil : clean_name(plan.fetch("folder_title"))
      if job.processing_options.key?("folder_mode")
        naming = apply_requested_names!(job, source, data.fetch(:folder), plan)
      elsif title && title != source.name
        siblings = job.organization.drive_items.active.where(parent_id: source.parent_id, extension: source.extension).where.not(id: source.id)
        source.update!(name: available_folder_name(siblings, title))
      end
      naming ||= job.keep_names? ? {} : { source: name_outcome(title, previous, source.name) }
      finished = self.class.connection.select_value("SELECT finish_ai_audio_collection_apply(#{job.id}, #{self.class.connection.quote(token)})")
      raise Unavailable unless finished == true

      corrected_count = saved.fetch("items").count do |before|
        revised = edits.fetch(before.fetch("id"))["text"]
        revised.present? && revised != (before["corrected"].presence || before["raw"])
      end
      # 移した先に同じ名前があると番号が付く。命名の結果と混ぜないよう、移す前に確かめる。
      renamed = source.name != previous
      tagging = { **assign_tags!(job, data, saved, plan), **place!(job, data, saved, plan) }
      AiAuditEvent.create!(
        organization_id: job.organization_id, actor_user_id: job.organization_membership.user_id,
        audio_job_id: job.id, event: "completed", operation: "collection_review",
        details: { source_id: source.id, naming_only: true, **tagging, segment_count: edits.size, corrected_count: corrected_count,
          source_renamed: renamed, naming: naming.presence, **(job.keep_names? ? { keep_names: true } : {}) }.compact
      )
    end

    def assign_tags!(job, data, saved, plan)
      AutoTagging.new(job).apply!(offered: saved["tags"], selected: plan["tags"], items: data[:segments].transform_keys(&:id))
    end

    def place!(job, data, saved, plan)
      AutoPlacement.new(job).apply!(offered: saved["placement"], selected: plan["placements"], items: data[:segments].transform_keys(&:id))
    end

    # @return [Hash] 名前を付ける対象（source・folder）ごとの結果
    def apply_requested_names!(job, source, folder, plan)
      title = clean_name(plan.fetch("folder_title"))
      targets = {}
      targets[:source] = source unless job.keep_names?
      targets[:folder] = folder if folder && job.processing_options["folder_mode"] == "ai"
      targets.transform_values do |item|
        next name_outcome(nil, item.name, item.name) unless title

        previous = item.name
        siblings = job.organization.drive_items.active.where(parent_id: item.parent_id, extension: item.extension).where.not(id: item.id)
        item.update!(name: available_folder_name(siblings, title))
        name_outcome(title, previous, item.name)
      end
    end

    # no_title … 使える名前の案が無かった、same … 案が今の名前と同じだった、renamed … 名前を変えた
    def name_outcome(title, previous, current)
      return "no_title" unless title

      current == previous ? "same" : "renamed"
    end

    def save_organized_analysis!(analysis, edit)
      return if analysis.transcription.blank?

      corrected = edit["text"].presence || analysis.summary&.fetch("corrected_transcription", nil) || analysis.transcription
      # What the review returned is kept whatever its length. An empty
      # summary or formatted text keeps the transcript.
      summary = edit["summary"].is_a?(String) && edit["summary"].present? ? edit["summary"] : corrected
      formatted = edit["formatted"].is_a?(String) && edit["formatted"].present? ? edit["formatted"] : corrected

      usage = analysis.ai_audio_analysis_usages.find_by(operation: "summary", state: "reserved")
      raise Unavailable unless usage || analysis.summary_state == "succeeded"

      # The model whose answer named and summarized this material; none when
      # the material kept its transcript because no answer came for it.
      model = AnalysisWorker.model_name(edit["model"])
      analysis.update!(summary_state: "succeeded", summary_model: model, error_code: nil,
        summarized_at: Time.current, summary: { summary: summary, formatted_transcription: formatted,
          corrected_transcription: corrected, correction_status: model ? "applied" : "not_applied", filename_title: clean_name(edit["title"]),
          category: edit["category"].is_a?(String) ? edit["category"] : "", keywords: review_terms(edit["keywords"]),
          entities: review_terms(edit["entities"]) },
        # 駅名の意思決定より前の本文。履歴でだけ使い、確定した本文（summary・語の補正）とは別に残す。
        text_model_transcription: edit["text_model_text"].is_a?(String) ? edit["text_model_text"].presence : nil)
      # 応答に含まれなかった素材は原文のまま残しただけなので、送信の実績だけを残して利用枠を返す（部分成功）。
      usage&.update!({ state: model ? "consumed" : "unknown", model: model }.compact)
      AnalysisLog.record(analysis, "completed", "summary", reservation_id: usage&.id, model: model,
        request_count: usage&.request_count, collection_pipeline: "two_stage")
    end

    def review_terms(terms)
      Array(terms).grep(String)
    end

    def destination_candidates(job, selected: nil)
      return [] unless job.processing_options["routing"] && job.destination_id

      target = selected ? "WHERE id = #{Integer(selected)}" : ""
      self.class.connection.select_all(<<~SQL).to_a
        WITH RECURSIVE folders(id, path, depth, visited) AS (
          SELECT id, ''::text, 0, ARRAY[id]
          FROM drive_items
          WHERE id = #{job.destination_id} AND organization_id = #{job.organization_id}
            AND item_type = 1 AND deleted_at IS NULL AND purged_at IS NULL
          UNION ALL
          SELECT child.id, LEFT(CONCAT_WS(' / ', NULLIF(folders.path, ''), child.name), 350),
                 folders.depth + 1, folders.visited || child.id
          FROM folders JOIN drive_items AS child ON child.parent_id = folders.id
          WHERE child.organization_id = #{job.organization_id} AND child.item_type = 1
            AND child.deleted_at IS NULL AND child.purged_at IS NULL
            AND child.id <> #{job.output_folder_id} AND NOT child.id = ANY(folders.visited)
            AND folders.depth < 8
        )
        SELECT id, path FROM (SELECT id, path FROM folders WHERE depth > 0) AS candidates
        #{target}
        ORDER BY path, id LIMIT 100
      SQL
    end

    def available_folder_name(siblings, name)
      candidate = name
      index = 1
      while siblings.exists?(name: candidate)
        suffix = " (#{index})"
        candidate = name.truncate_bytes(240 - suffix.bytesize, omission: "").rstrip + suffix
        index += 1
      end
      candidate
    end

    # A name proposed for a file or folder, made usable: characters a name
    # cannot hold become their full-width forms, control characters go, and
    # it is cut to what a name holds with its number. Nothing usable left
    # keeps the current name (nil).
    NAME_REPLACEMENTS = { "<" => "＜", ">" => "＞", ":" => "：", '"' => "”", "/" => "／", "\\" => "＼",
                          "|" => "｜", "?" => "？", "*" => "＊" }.freeze

    def clean_name(name)
      return unless name.is_a?(String)

      name = name.scrub("").gsub(/[<>:"\/\\|?*]/, NAME_REPLACEMENTS).gsub(/[\p{Cc}\p{Cf}]/, "").strip
      name = name.truncate_bytes(236, omission: "").rstrip
      name unless name.empty? || %w[. ..].include?(name)
    end
  end
end
