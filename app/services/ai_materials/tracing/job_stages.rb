module AiMaterials
  module Tracing
    # 1つのジョブの処理工程と、その結果。
    #
    # 状態は、保存されている行（ジョブ・バッチ・解析・全体補正）と監査イベントだけから決める。どちらにも残っていない
    # 工程は unrecorded とし、前後の工程から成否を推測しない。
    #
    #   succeeded / failed / running / waiting / cancelled（人が止めた）
    #   partial        … 一部の素材・対象だけに結果があるもの
    #   no_result      … 処理は終わったが、使える結果が得られなかったもの（名前の案が無いなど）
    #   not_applicable … 設定や素材の都合で、行わないと決まっているもの（reason に理由）
    #   blocked        … 前の工程の失敗や中断で、行われなかったもの
    #   unrecorded     … 記録が無く分からないもの
    class JobStages
      KEYS = %w[split transcription assignment text_correction proper_nouns naming tagging apply].freeze
      SKIPPED_STATIONS = { "disabled" => "disabled_by_policy", "no_station_names" => "no_station_names", "no_candidates" => "no_candidates" }.freeze
      STOPPED = %w[failed blocked cancelled].freeze

      # @param events [Array<AiAuditEvent>] ジョブのイベント（古い順）。facts に本文を除いた details を持つ
      # @param review [Hash, nil] JobTrace が読んだ全体補正の行
      def initialize(job, events:, review:)
        @job = job
        @events = events
        @review = review
        @options = job.processing_options
        @analyses = AiAudioAnalysis.joins(:ai_audio_segment).where(ai_audio_segments: { ai_audio_job_id: job.id })
          .pluck(:transcription_state, :summary_state, :error_code, :transcription_method, Arel.sql("COALESCE(ai_audio_analyses.transcription, '') <> ''"),
            Arel.sql("ai_audio_analyses.summary ->> 'correction_status'"))
          .map { |values| %i[transcription summary error method text correction].zip(values).to_h }
        @segment_count = job.ai_audio_segments.count
        @applied = event("completed", "collection_review")
      end

      def to_a
        @stages = {}
        KEYS.each { |key| @stages[key] = { key: key, **send(key) }.compact }
        @stages.values
      end

      private

      def split
        completed = event("completed", "split")
        times = { started_at: iso(event("queued", "split")&.created_at || @job.created_at), finished_at: iso(completed&.created_at) }
        if completed.nil? && @segment_count.zero? && @job.naming_only? && @options["transcription"] == "none"
          return { status: "not_applicable", reason: "nothing_requested" }
        end

        case @job.state
        when "queued" then { status: ended? ? "cancelled" : "waiting", reason: (@job.browser_vad_pending? ? "browser_vad" : "queue"), **times }
        when "running"
          # 区間の候補はそろっている。素材が確定して揃うのは全体補正の後なので、まだ終わったとはしない。
          return { status: "running", reason: "material_#{@job.material_phase}", counts: { segments: @segment_count }, **times.except(:finished_at) } if @job.materials_pending?

          { status: "running", reason: @job.split_stage, **times }
        when "failed" then { status: "failed", reason: @job.error_code, **times, finished_at: iso(event("failed", "split")&.created_at) }
        else { status: "succeeded", counts: { segments: @segment_count }, **times }
        end
      end

      def transcription
        return { status: "unrecorded" } if @options.nil? && @analyses.empty?
        return { status: "not_applicable", reason: "not_requested" } if @options && @options["transcription"] == "none" && @analyses.empty?
        return before_split unless @job.state == "completed" || %w[transcribing finalizing].include?(@job.material_phase)
        return { status: "not_applicable", reason: "no_segments" } if @segment_count.zero?

        states = @analyses.pluck(:transcription)
        counts = { segments: @segment_count, succeeded: states.count("succeeded"), failed: states.count("failed") }
        times = { started_at: iso(first_event(%w[claimed queued], TRANSCRIPTIONS)&.created_at), finished_at: iso(event("audio_metrics", "transcription")&.created_at) }
        status, reason = if states.include?("running") then [ "running" ]
        elsif states.include?("queued") then [ ended? ? "cancelled" : "waiting", waiting_reason ]
        elsif states.include?("failed") then @analyses.any? { |row| row[:error] == QuotaWaitCancel::CODE } ? [ "cancelled", QuotaWaitCancel::CODE ] : [ "failed", last_failure(TRANSCRIPTIONS) ]
        elsif states.size < @segment_count || states.include?("idle") then ended? ? [ "cancelled" ] : [ "waiting", "browser" ]
        else [ "succeeded", ("transcript_partially_missing" if TranscriptRecovery.missing_ranges(@job).any?) ]
        end
        { status: status, reason: reason, counts: counts, **(status.in?(%w[running waiting]) ? times.except(:finished_at) : times) }
      end

      TRANSCRIPTIONS = %w[transcription browser_transcription].freeze

      # 語を素材へ割り当てる工程。文字起こしの保存と同じ transaction で行うので、独立した失敗は無い。
      def assignment
        previous = @stages.fetch("transcription")
        return previous.slice(:status, :reason) if previous[:status] == "not_applicable"

        words = @job.ai_audio_transcript_words
        assigned, unassigned = words.where.not(ai_audio_segment_id: nil).count, words.where(ai_audio_segment_id: nil).count
        counts = { assigned_words: assigned, unassigned_words: unassigned }
        return { status: "succeeded", counts: counts } if previous[:status] == "succeeded" && (assigned + unassigned).positive?
        if previous[:status] == "succeeded"
          # 発話の無い録音には語が無い。文章があるのに語が無いのは、語を保存する前に処理したジョブ。
          return @analyses.any? { |row| row[:text] } ? { status: "unrecorded", reason: "before_word_records" } : { status: "succeeded", counts: counts }
        end
        return { status: "failed", reason: "partial", counts: counts } if previous[:status] == "failed" && (assigned + unassigned).positive?

        after(previous)
      end

      def text_correction
        return { status: "unrecorded" } if @options.nil?
        return { status: "not_applicable", reason: "not_selected" } unless @options["gemini"]
        return per_segment_correction unless @review && @job.two_stage_collection?

        done = @review["text_completed"] || @review["state"] == "succeeded"
        return { **corrected_materials, finished_at: iso(stage_event("text")&.created_at) } if done

        review_status
      end

      # 補正の応答に含まれなかった素材は、元の文章のまま確定する。段階が終わっても、すべてを補正できたとは限らない。
      # どの素材に応答があったかは反映のときに決まるので、反映の前は数えない。
      def corrected_materials
        spoken = @analyses.select { |row| row[:text] }
        return { status: "succeeded" } unless @applied && spoken.any?

        unanswered = spoken.count { |row| row[:correction] == "not_applied" }
        return { status: "succeeded" } if unanswered.zero?

        { status: unanswered == spoken.size ? "no_result" : "partial", reason: "unanswered_materials",
          counts: { segments: spoken.size, unanswered_materials: unanswered } }
      end

      # 素材ごとに補正していた頃のジョブと、全体補正の無い環境。
      def per_segment_correction
        states = @analyses.pluck(:summary)
        return { status: "failed", reason: last_failure(%w[summary]) } if states.include?("failed")
        return { status: "running" } if states.include?("running")
        return { status: "waiting", reason: "queue" } if states.include?("queued")
        return { status: "succeeded", counts: { segments: states.size } } if states.any? && @analyses.all? { |row| row[:summary] == "succeeded" || !row[:text] }

        after(@stages.fetch("transcription"))
      end

      def proper_nouns
        return { status: "unrecorded" } if @options.nil?
        return { status: "not_applicable", reason: "not_selected" } unless @options["gemini"]
        return { status: "not_applicable", reason: "disabled_by_policy" } unless @options["proper_noun_correction"]

        stations = @review&.fetch("stations", nil)
        return after_review("text_correction") unless stations

        skipped = stations["skipped"]
        return { status: "not_applicable", reason: SKIPPED_STATIONS[skipped] } if SKIPPED_STATIONS.key?(skipped)
        # 応答が使えなかったか、要求が拒まれた。文章補正の結果をそのまま確定している。
        return { status: "failed", reason: skipped } if skipped

        decisions = Array(stations["decisions"]).grep(Hash)
        { status: "succeeded", finished_at: iso(stage_event(CollectionReviewBoard::STATION_STAGE)&.created_at),
          counts: { decided: decisions.size, replaced: decisions.count { |decision| decision["outcome"] == "replaced" } } }
      end

      # 素材・元ファイル・フォルダの名前。案は文章補正と一緒に作られ、反映の工程で付く。反映が終わったことは、名前が
      # 付いたことを意味しないので、対象ごとの結果（naming）から決める。
      def naming
        return { status: "unrecorded" } if @options.nil?
        return { status: "not_applicable", reason: "not_selected" } unless @options["gemini"]
        return { status: "not_applicable", reason: "disabled_by_user" } if @job.keep_names? && @options["folder_mode"] != "ai"
        return before_apply("text_correction") unless @applied
        # 素材を補正の後に作るジョブでは、題名は決まっていても、付けるファイルがまだ揃っていない。
        return { status: @job.state == "failed" ? "failed" : "running", reason: @job.state == "failed" ? @job.error_code : "material_finalizing" } if @job.materials_pending?

        facts = @applied["facts"]
        finished = { finished_at: iso(@applied.created_at) }
        return { **naming_result(facts["naming"]), **finished } if facts["naming"].present?

        # 結果を対象ごとに残す前のジョブ。名前が変わった記録があれば付いたと言えるが、変わっていないときは、
        # 案が無かったのか、同じ名前だったのかを区別できない。folder_moved は移動なので、名前の根拠にしない。
        renamed = facts.slice("renamed_count", "source_renamed", "folder_renamed")
        changed = renamed.values.any? { |value| value.is_a?(Integer) ? value.positive? : value == true }
        { status: changed ? "succeeded" : "unrecorded", reason: ("naming_outcome_unrecorded" unless changed), counts: renamed.presence, **finished }
      end

      def naming_result(outcome)
        materials = outcome["materials"] || {}
        items = outcome.values_at("source", "folder").compact
        targets = materials["total"].to_i + items.size
        named = materials["proposed"].to_i + items.count { |item| item != "no_title" }
        renamed = materials["renamed"].to_i + items.count("renamed")
        status = if named.zero? then "no_result"
        elsif named < targets then "partial"
        else "succeeded"
        end
        reason = if named.zero? then "no_title"
        elsif named < targets then "some_without_title"
        elsif renamed.zero? then "no_change"
        end
        { status: status, reason: reason, counts: { name_targets: targets, names_proposed: named, renamed_count: renamed,
          source_name: outcome["source"], folder_name: outcome["folder"] }.compact }
      end

      def tagging
        return { status: "unrecorded" } if @options.nil?
        return { status: "not_applicable", reason: "not_selected" } unless @options["gemini"]
        return { status: "not_applicable", reason: "disabled_by_policy" } unless @options["auto_tagging"]
        return before_apply("proper_nouns") unless @applied

        facts = @applied["facts"]
        return { status: "failed", reason: "tagging_failed" } if facts["tagging_failed"]
        # モデルに尋ねなかったとき、または応答を使えなかったときは件数が残らない（AutoTagging#apply!）。
        unless facts.key?("tagged_count")
          return { status: "failed", reason: "tag_call_failed" } if decision_call_failed?

          return { status: "unrecorded", reason: "not_asked" }
        end

        { status: "succeeded", finished_at: iso(@applied.created_at), counts: facts.slice("tagged_count", "rejected_tag_count"),
          reason: ("no_change" if facts["tagged_count"].zero?) }
      end

      def apply
        return { status: "unrecorded" } if @options.nil?
        return { status: "not_applicable", reason: "not_selected" } unless @options["gemini"]
        return { status: "succeeded", finished_at: iso(@applied.created_at), counts: @applied["facts"].slice("segment_count", "corrected_count") } if @applied
        return per_segment_correction if @review.nil?
        return { status: "succeeded" } if @review["state"] == "succeeded"
        return { status: "running", started_at: iso(@review["updated_at"]) } if @review["state"] == "applying"
        return { status: "failed", reason: @review["error_code"] } if @review["state"] == "failed" && @review["error_code"].to_s.match?(/\Areview_(apply|stale|checkpoint)/)

        before_apply("text_correction")
      end

      # 意思決定の呼び出しが使えなかったか。タグだけを尋ねた呼び出しの失敗は、全体の処理を止めずに進む。
      def decision_call_failed?
        calls = @events.select { |event| event.event == "provider_post" && event["facts"]["stage"] == CollectionReviewBoard::STATION_STAGE }.last&.[]("provider_calls")
        Array(calls).grep(Hash).last&.fetch("verdict", nil).in?(%w[unusable provider_error no_answer undetermined])
      end

      # 全体補正の行の状態。工程の途中で止まったものは、その理由（error_code）を付ける。
      def review_status
        case @review["state"]
        when "running", "applying" then { status: "running" }
        when "waiting"
          return after(@stages.fetch("transcription")) if (STOPPED + %w[running waiting]).include?(@stages.fetch("transcription")[:status])

          { status: ended? ? "cancelled" : "waiting", reason: @review["error_code"] || "queue", next_attempt_at: iso(@review["next_attempt_at"]) }
        when "skipped" then { status: "not_applicable", reason: @review["error_code"] == "review_no_segments" ? "no_segments" : @review["error_code"] }
        when "failed"
          return { status: "blocked", reason: @review["error_code"] } if @review["error_code"] == "review_prerequisite_failed"
          return { status: "cancelled", reason: @review["error_code"] } if @review["error_code"] == "review_cancelled"

          { status: "failed", reason: @review["error_code"] }
        else { status: "unrecorded" }
        end
      end

      # 前の工程が終わっていれば全体補正の状態、終わっていなければ前の工程に従う。
      def after_review(key)
        previous = @stages.fetch(key)
        return after(previous) unless %w[succeeded not_applicable].include?(previous[:status])
        return { status: "not_applicable", reason: "no_segments" } if previous[:reason] == "no_segments"
        return { status: "unrecorded" } unless @review

        review_status
      end

      # 反映の工程で決まるもの（名前・タグ・保存）。補正が動いている間は、まだ始まっていない。
      def before_apply(key)
        result = after_review(key)
        return result unless result[:status] == "running" && @review["state"] == "running"

        { status: "waiting", reason: "previous_stage" }
      end

      def after(previous)
        case previous[:status]
        when *STOPPED then { status: "blocked", reason: "previous_stage", blocked_by: previous[:blocked_by] || previous[:key] }
        when "running", "waiting" then { status: "waiting", reason: "previous_stage" }
        when "not_applicable" then previous.slice(:status, :reason)
        else { status: "unrecorded" }
        end
      end

      def before_split
        after(@stages.fetch("split"))
      end

      def ended?
        return @ended if defined?(@ended)

        @ended = @job.browser_run_state == "ended"
      end

      def waiting_reason
        return "quota_waiting" if @analyses.any? { |row| row[:error] == "quota_waiting" } || @job.ai_audio_transcription_batches.exists?(state: "quota_waiting")

        "queue"
      end

      def last_failure(operations)
        facts = @events.reverse.find { |event| event.event.in?(%w[failed usage_rejected]) && operations.include?(event.operation) }&.[]("facts")
        facts && (facts["failure_code"] || facts["reason"])
      end

      def stage_event(stage)
        @events.reverse.find { |event| event.event == "stage_saved" && event["facts"]["stage"] == stage }
      end

      def event(name, operation)
        @events.reverse.find { |event| event.event == name && event.operation == operation }
      end

      def first_event(names, operations)
        @events.find { |event| names.include?(event.event) && operations.include?(event.operation) }
      end

      def iso(value)
        value = Time.zone.parse(value) if value.is_a?(String)
        value&.utc&.iso8601
      end
    end
  end
end
