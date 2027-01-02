module AiMaterials
  class SegmentAnalyses
    MAX_ATTEMPTS = 4
    BROWSER_MODEL = "onnx-community/whisper-base"
    BROWSER_MODELS = [ BROWSER_MODEL, "onnx-community/whisper-large-v3-turbo", "onnx-community/whisper-tiny" ].freeze
    LEASE = 15.minutes

    class Rejected < StandardError; end

    def enqueue(segment, operation, correct_transcription: false)
      if operation == "transcription" && segment.ai_audio_job.batch_transcription?
        # A public segment action must never start a Whisper request for this job.
        return segment.ai_audio_analysis || raise(Rejected, "この素材の文字起こしは利用できません")
      end
      with_analysis(segment) do |analysis|
        if operation == "summary" && analysis.invalid_browser_transcript?
          raise Rejected, "端末の文字起こしに異常があるため、文字起こしをやり直してください"
        end
        next analysis if analysis.active?

        column = analysis.state_column(operation)
        processed = operation == "summary" ? analysis.correction_complete? : analysis.transcription_method == "cloud"
        if analysis.public_send(column) == "succeeded" && processed
          if operation == "transcription" && correct_transcription
            analysis.update!(correction_requested: true)
            enqueue_requested_summary!(analysis)
          end
          next analysis
        end

        if operation == "summary" && !(analysis.transcription_state == "succeeded" && analysis.transcription.present?)
          raise Rejected, "要約する文字起こしがありません"
        end
        SubmissionQuota.readmit!(segment.ai_audio_job)
        changes = operation == "transcription" ? { transcription_method: "cloud", correction_requested: correct_transcription } : {}
        enqueue_locked!(analysis, operation, changes)
        segment.ai_audio_job.await_completion_notice!
        analysis
      end
    rescue UsageBudget::Limit => error
      record_usage_rejection(segment.ai_audio_analysis.reload, operation, error)
      raise
    end

    def enqueue_organized_cloud!(segment, job)
      with_analysis(segment) do |analysis|
        unless AnalysisAccess.allowed?(job.organization_membership, "transcription")
          analysis.update!(transcription_state: "failed", error_code: "source_unavailable")
          next
        end
        begin
          enqueue_locked!(analysis, "transcription", transcription_method: "cloud", correction_requested: job.processing_options.fetch("gemini"))
        rescue UsageBudget::Limit => error
          analysis.update!(transcription_state: "failed", error_code: "analysis_limit")
          record_usage_rejection(analysis, "transcription", error)
        end
      end
    end

    def save_browser(segment, payload)
      model = payload["model"]
      text = payload["transcription"]
      language = payload["language"]
      duration_ms = payload["duration_ms"]
      expected_duration = segment.end_ms - segment.start_ms
      unless payload["schema_version"].eql?(1) && BROWSER_MODELS.include?(model) &&
          text.is_a?(String) && text.length <= Limits::MAX_TRANSCRIPT_CHARS &&
          [ nil, "ja", "en" ].include?(language) &&
          duration_ms.is_a?(Integer) && duration_ms.positive? && duration_ms <= Limits::BROWSER_TRANSCRIPT_MS &&
          (duration_ms - expected_duration).abs <= 500 &&
          payload["source_sha256"] == segment.drive_item.file_hash
        raise Rejected, "端末の解析結果と元音声が一致しません"
      end

      if BrowserTranscriptQuality.invalid?(text)
        raise Rejected, "端末の文字起こしに異常があるため、文字起こしをやり直してください"
      end
      segments = TranscriptionSegments.validate!(payload["transcription_segments"], expected_duration + 500)

      with_analysis(segment) do |analysis|
        raise Rejected, "別の解析を処理中です" if analysis.active?

        if analysis.transcription_state == "succeeded" && analysis.transcription_method == "browser" &&
            analysis.transcription_model == model && analysis.transcription == text &&
            analysis.language == language && analysis.transcription_segments == segments
          if payload["correct_transcription"] == true && !analysis.correction_complete?
            analysis.update!(correction_requested: true)
            enqueue_requested_summary!(analysis)
          end
          next analysis
        end

        analysis.update!(
          transcription_state: "succeeded", transcription_method: "browser",
          transcription: text, transcription_model: model, language: language, transcription_segments: segments, transcribed_at: Time.current,
          summary_state: "idle", summary: nil, summary_model: nil, text_model_transcription: nil, error_code: nil,
          correction_requested: payload["correct_transcription"] == true
        )
        TranscriptWords.store_material!(analysis)
        TranscriptSentences.rebuild!(segment.ai_audio_job)
        AnalysisLog.record(analysis, "saved", "browser_transcription", model: model, audio_ms: duration_ms,
          **AudioMetrics.segment(segment))
        enqueue_requested_summary!(analysis)
        AudioMetrics.transcription_finished!(segment.ai_audio_job)
        analysis
      end
    rescue TranscriptionSegments::Invalid
      raise Rejected, "文字起こしの区間情報が元音声と一致しません"
    end

    # 呼び出し元が解析レコードをロックしたまま、文字起こしの保存と次のジョブの登録を確定する。
    def enqueue_requested_summary!(analysis)
      return unless analysis.correction_requested

      analysis.update!(correction_requested: false)
      membership = analysis.ai_audio_segment.ai_audio_job.organization_membership
      return unless AnalysisAccess.allowed?(membership, "summary") && analysis.transcription.present?
      return unless ProcessingOptions.permits?(analysis.ai_audio_segment.ai_audio_job, "summary")
      return if analysis.invalid_browser_transcript? || analysis.correction_complete?

      enqueue_locked!(analysis, "summary")
    rescue UsageBudget::Limit => error
      analysis.update!(summary_state: "failed", error_code: "analysis_limit")
      record_usage_rejection(analysis, "summary", error)
    rescue Rejected
      analysis.update!(summary_state: "failed", error_code: "retry_limit")
      AnalysisLog.record(analysis, "failed", "summary", reason: "retry_limit")
    end

    private

    def record_usage_rejection(analysis, operation, error)
      AnalysisLog.record(analysis, "usage_rejected", operation, reason: "analysis_limit", **error.details)
    end

    def enqueue_locked!(analysis, operation, changes = {})
      if analysis.ai_audio_analysis_usages.attempts(operation).count >= MAX_ATTEMPTS
        raise Rejected, "解析の再試行上限に達しました"
      end

      reservation = UsageBudget.new.reserve!(analysis, operation)
      analysis.update!(changes.merge(analysis.state_column(operation) => "queued", error_code: nil, allocation_wait: false))
      AnalysisLog.record(analysis, "queued", operation, reservation_id: reservation.id,
        audio_ms: reservation.audio_ms, request_count: reservation.request_count)
    rescue UsageBudget::Limit => error
      raise unless error.recoverable?

      # The organization's allocation recovers when its period ends. The work
      # waits until then, like a provider quota wait; it is reserved when it
      # runs. A switched-off or too small allocation still refuses.
      analysis.update!(changes.merge(analysis.state_column(operation) => "queued", error_code: "quota_waiting",
        available_at: error.recovers_at, allocation_wait: true))
      AnalysisLog.record(analysis, "quota_waiting", operation, reason: "analysis_limit",
        retry_at: error.recovers_at.utc.iso8601, **error.details)
    end

    def with_analysis(segment)
      sha = segment.drive_item.file_hash
      raise Rejected, "音声の版を確認できません" unless sha.is_a?(String) && sha.match?(/\A[0-9a-f]{64}\z/)

      analysis = AiAudioAnalysis.find_or_create_by!(ai_audio_segment: segment) { |item| item.source_sha256 = sha }
      analysis.with_lock do
        raise Rejected, "分割後に音声の版が変わりました" unless analysis.source_sha256 == sha

        yield analysis
      end
    end
  end
end
