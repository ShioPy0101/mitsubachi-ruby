module AiMaterials
  class SegmentAnalyses
    MAX_TEXT = 12_000
    MAX_ATTEMPTS = 4
    BROWSER_MODEL = "onnx-community/whisper-base"
    LEASE = 15.minutes

    class Rejected < StandardError; end

    def enqueue(segment, operation)
      with_analysis(segment) do |analysis|
        if operation == "summary" && analysis.invalid_browser_transcript?
          raise Rejected, "端末の文字起こしに異常があるため、文字起こしをやり直してください"
        end
        next analysis if analysis.active?

        column = analysis.state_column(operation)
        processed = operation == "summary" ? analysis.summary&.key?("filename_title") : analysis.transcription_method == "cloud"
        if analysis.public_send(column) == "succeeded" && processed
          next analysis
        end

        if operation == "summary" && !(analysis.transcription_state == "succeeded" && analysis.transcription.present?)
          raise Rejected, "要約する文字起こしがありません"
        end
        if analysis.ai_audio_analysis_usages.where(operation: operation).where.not(state: "released").count >= MAX_ATTEMPTS
          raise Rejected, "解析の再試行上限に達しました"
        end

        reservation = UsageBudget.new.reserve!(analysis, operation)
        changes = { column => "queued", error_code: nil }
        changes[:transcription_method] = "cloud" if operation == "transcription"
        analysis.update!(changes)
        AnalysisLog.record(analysis, "queued", operation, reservation_id: reservation.id,
          audio_ms: reservation.audio_ms, request_count: reservation.request_count)
        analysis
      end
    rescue UsageBudget::Limit
      AnalysisLog.record(segment.ai_audio_analysis.reload, "usage_rejected", operation)
      raise
    end

    def save_browser(segment, payload)
      text = payload["transcription"]
      language = payload["language"]
      duration_ms = payload["duration_ms"]
      expected_duration = segment.end_ms - segment.start_ms
      unless payload["schema_version"].eql?(1) && payload["model"] == BROWSER_MODEL &&
          text.is_a?(String) && text.length <= MAX_TEXT &&
          [ nil, "ja", "en" ].include?(language) &&
          duration_ms.is_a?(Integer) && duration_ms.positive? && duration_ms <= 300_000 &&
          (duration_ms - expected_duration).abs <= 500 &&
          payload["source_sha256"] == segment.drive_item.file_hash
        raise Rejected, "端末の解析結果と元音声が一致しません"
      end

      if BrowserTranscriptQuality.invalid?(text)
        raise Rejected, "端末の文字起こしに異常があるため、文字起こしをやり直してください"
      end

      with_analysis(segment) do |analysis|
        raise Rejected, "別の解析を処理中です" if analysis.active?

        next analysis if analysis.transcription_state == "succeeded" && analysis.transcription_method == "browser" &&
          analysis.transcription == text && analysis.language == language

        analysis.update!(
          transcription_state: "succeeded", transcription_method: "browser",
          transcription: text, transcription_model: BROWSER_MODEL, language: language,
          summary_state: "idle", summary: nil, summary_model: nil, error_code: nil
        )
        AnalysisLog.record(analysis, "saved", "browser_transcription", model: BROWSER_MODEL, audio_ms: duration_ms)
        analysis
      end
    end

    private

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
