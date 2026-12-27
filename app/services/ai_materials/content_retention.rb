module AiMaterials
  # AI とやり取りした本文のうち、調査のためだけに残しているものを期限で消す。
  #
  # 行は消さない。ai_audio_transcription_requests の response は貸し出し直したバッチが使い、ai_audit_events は利用量の
  # 集計が読むため。ステータス・時刻・トークン数・判定の理由も残し、消した時刻を「保存していなかった」と区別できる形で残す。
  #
  #   14日 … 送信本文、採用した生の応答（ファイルを含む）
  #   30日 … 採用しなかった生の応答
  #
  # 解析後の結果（response・語・補正の結果）は処理の記録なので、ここでは消さない。
  class ContentRetention
    USED_DAYS = 14
    REFUSED_DAYS = 30
    BATCH = 50

    # 本文を保存した時刻から、それを消す時刻を求める。
    # @param verdict [String, nil] 呼び出しの判定。送信本文では nil
    def self.expires_at(recorded_at, verdict = nil)
      recorded_at + (refused?(verdict) ? REFUSED_DAYS : USED_DAYS).days
    end

    # 採用しなかったものと、採用したか判定できなかったもの。どちらも障害の調査に使う。
    def self.refused?(verdict)
      %w[unusable undetermined].include?(verdict)
    end

    def initialize(now: Time.current)
      @now = now
      @used = now - USED_DAYS.days
      @refused = now - REFUSED_DAYS.days
      @stamp = now.utc.iso8601
    end

    # @return [Hash] 種類ごとの、本文を消した行の数
    def call
      counts = { audit_events: expire_events, refused_transcriptions: expire_refused_transcriptions, answer_files: expire_answer_files,
        retained_responses: expire_retained_responses, orphaned_file_days: ProviderAnswerFile.sweep(before: @used.utc.to_date - 1) }
      SystemEvents::Recorder.record!(event_type: "maintenance.ai_content_retention_completed", severity: "info", source: "maintenance",
        metadata: { expired_counts: counts })
      counts
    end

    private

    # 送信本文と、文章系の生の応答。
    def expire_events
      last = 0
      count = 0
      loop do
        # 索引（idx_ai_audit_retained_content）と同じ条件。本文を消し終えた行は読まない。
        events = AiAuditEvent.where("outline IS NOT NULL AND NOT (outline ? 'content_expired_at')").where(id: (last + 1).., created_at: ...@used)
          .order(:id).limit(BATCH).to_a
        break if events.empty?

        last = events.last.id
        events.each do |event|
          details = expired_details(event)
          next if details == event.details

          event.update_columns(details: details)
          count += 1
        end
      end
      count
    end

    def expired_details(event)
      details = event.details.deep_dup
      old = event.created_at < @refused
      if details["provider_posts"].is_a?(Array)
        details["provider_posts"].grep(Hash).each do |post|
          expire!(post, "body")
          expire!(post, "response") if old || !self.class.refused?(post["verdict"])
        end
      end
      expire!(details, "provider_response") if old
      kept = details.key?("provider_response") || Array(details["provider_posts"]).grep(Hash).any? { |post| post.key?("response") }
      details["content_expired_at"] = @stamp unless kept
      details
    end

    def expire!(record, key)
      record["#{key}_expired_at"] = @stamp if record.key?(key) && !record.delete(key).nil?
    end

    def expire_refused_transcriptions
      update_each(AiAudioTranscriptionRequest.where(created_at: ...@refused).where("unusable ? 'body'")) do |request|
        unusable = request.unusable.dup
        expire!(unusable, "body")
        request.update_columns(unusable: unusable)
      end
    end

    # 控えを先に書き換える。ファイルを消せずに終わっても、日付のディレクトリごと後で消える（ProviderAnswerFile.sweep）。
    def expire_answer_files
      update_each(AiAudioTranscriptionRequest.where(created_at: ...@used).where("raw_answer ? 'storage_key'")) do |request|
        saved = request.raw_answer
        request.update_columns(raw_answer: saved.except("storage_key").merge("expired_at" => @stamp))
        ProviderAnswerFile.delete(saved)
      end
    end

    # 素材ごとの処理が最後の失敗で残した応答。途中までの結果（result）は再開に使うので残す。
    # updated_at は全体補正が素材の変化を見分けるのに使うので動かさない。
    def expire_retained_responses
      update_each(AiAudioAnalysis.where("retained_response ? 'provider_response' OR retained_response -> 'result' ? 'provider_posts'")) do |analysis|
        # 読んでから書くまでに、新しい失敗が上書きしていることがある。
        analysis.with_lock do
          retained = analysis.retained_response
          recorded_at = Time.iso8601(retained["recorded_at"].to_s) if retained.is_a?(Hash)
          next false if recorded_at.nil?

          changed = retained.deep_dup
          expire!(changed, "provider_response") if recorded_at < @refused
          # 送信本文と応答は監査イベントにも同じものがある。
          changed["result"].delete("provider_posts") if recorded_at < @used && changed["result"].is_a?(Hash)
          next false if changed == retained

          analysis.update_columns(retained_response: changed)
        end
      rescue ArgumentError
        false
      end
    end

    # 本文を持つ行をまとめて読まない。1行が数MBになり得る。
    def update_each(scope)
      scope.ids.count { |id| scope.klass.find_by(id: id)&.then { |record| yield record } }
    end
  end
end
