module AiMaterials
  # 音声処理の各段階の音声長・削減率・処理時間。VAD の圧縮効果と処理コストを運用中に確かめるため、
  # 監査ログ（ai_audit_events の details）と構造化ログに残す。音声そのものは保存しない。
  #
  # 単位：
  # - ファイル（ジョブ。1 ジョブは 1 つの元ファイル）：分割の完了（split / completed）と、文字起こしが
  #   すべて終わったときの集計（transcription / audio_metrics）
  # - 送信バッチ：バッチの各試行（transcription / completed・failed・retry_scheduled など）
  # - 区間（Whisper）：区間の文字起こしの完了・失敗
  #
  # 論理的な長さ（処理対象：素材出力用区間・AI認識用の範囲）と、提供元へ実際に送った長さ（再試行・
  # 複数バッチの結合を含む累積）を分けて記録する。命名のみの素材出力用区間は素材を作っていない
  # 比較用の長さ（material_kind: "comparison"）。
  module AudioMetrics
    INTEGER_RANGE = (0..1_000_000_000)
    SPLIT_KEYS = %w[source_duration_ms detect_ms encode_ms].freeze
    DETECTIONS = %w[silence browser_vad].freeze
    # 発話検出（第1段階）の後の圧縮段階（Go の audio.Compression）。
    COMPRESSION_STAGES = %w[pauses stationary].freeze
    COMPRESSION_KEYS = %w[input_ms pauses_removed_ms stationary_removed_ms analysis_ms].freeze
    # ジョブの集計にファイル単位の値から引き継ぐ項目。
    STAGE_KEYS = %w[compression_stages vad_recognition_ms vad_removed_ms pauses_removed_ms stationary_removed_ms
      vad_reduction_percent pauses_reduction_percent stationary_reduction_percent analysis_ms].freeze
    # 試行ごとの送信量・処理時間（Go が報告する）。
    SENT_KEYS = %w[sent_audio_ms request_audio_ms render_ms transcribe_ms prepare_ms].freeze

    module_function

    # Go が分割の完了で送る値（metrics）を読む。不正な値は記録しない（分割自体は止めない）。
    def reported_split(raw)
      data = raw.is_a?(String) ? (JSON.parse(raw) rescue nil) : raw
      return {} unless data.is_a?(Hash)

      values = SPLIT_KEYS.each_with_object({}) do |key, result|
        value = data[key]
        result[key.to_sym] = value if value.is_a?(Integer) && INTEGER_RANGE.cover?(value)
      end
      values[:detection] = data["detection"] if DETECTIONS.include?(data["detection"])
      compression = reported_compression(data["compression"])
      values[:compression] = compression if compression
      volume = reported_volume(data["volume"])
      values[:volume] = volume if volume
      values
    end

    # 音量を揃えたときの利得と、その試行が測った録音のラウドネス・大きい標本・背景の床（16 kHz モノラル）。
    def reported_volume(data)
      return unless data.is_a?(Hash) && data["gain_db"].is_a?(Numeric) && BrowserVad::GAIN_RANGE.cover?(data["gain_db"]) &&
        [ true, false ].include?(data["measured"])

      measured = %w[integrated_lufs peak_dbfs floor_dbfs].to_h { |key| [ key.to_sym, data[key] ] }
        .select { |_key, value| value.is_a?(Numeric) && value.between?(-200, 20) }
      { gain_db: data["gain_db"], measured: data["measured"], **measured }
    end

    def reported_compression(data)
      return unless data.is_a?(Hash) && data["stages"].is_a?(Array) && (data["stages"] - COMPRESSION_STAGES).empty?

      values = COMPRESSION_KEYS.to_h { |key| [ key.to_sym, data[key] ] }
      return unless values.values.all? { |value| value.is_a?(Integer) && INTEGER_RANGE.cover?(value) }

      values.merge(stages: data["stages"].uniq)
    end

    # ファイル単位：素材出力用区間と AI認識用の範囲の長さ・数、削減率、前処理時間。
    def split(job, reported = {})
      segments = job.ai_audio_segments.to_a
      material_ms = segments.sum { |segment| segment.end_ms - segment.start_ms }
      recognition = segments.map { |segment| RecognitionRanges.for(segment) }
      recognition_ms = recognition.sum { |ranges| ranges.sum { |start_ms, end_ms| end_ms - start_ms } }
      source_ms = reported[:source_duration_ms]
      compression = reported[:compression]
      preprocessing = [ *reported.values_at(:detect_ms, :encode_ms), compression&.dig(:analysis_ms) ].compact
      {
        material_kind: job.naming_only? ? "comparison" : "files",
        source_duration_ms: source_ms,
        material_count: segments.size, material_ms: material_ms,
        recognition_count: recognition.sum(&:size), recognition_ms: recognition_ms,
        source_to_material_reduction_percent: reduction(material_ms, source_ms),
        material_to_recognition_reduction_percent: reduction(recognition_ms, material_ms),
        total_reduction_percent: reduction(recognition_ms, source_ms),
        detection: reported[:detection], detect_ms: reported[:detect_ms], encode_ms: reported[:encode_ms],
        preprocessing_ms: (preprocessing.sum if preprocessing.any?),
        volume_gain_db: reported.dig(:volume, :gain_db), volume_measured: reported.dig(:volume, :measured),
        loudness_lufs: reported.dig(:volume, :integrated_lufs), loudness_peak_dbfs: reported.dig(:volume, :peak_dbfs),
        loudness_floor_dbfs: reported.dig(:volume, :floor_dbfs),
        **stages(material_ms, recognition_ms, compression)
      }.compact
    end

    # AI認識用の範囲を作る段階ごとの削減：発話検出（第1段階）、間（第2段階）、定常区間（第3段階）。
    # 削減率はその段階に入った長さに対する割合。圧縮が動かなかったときは第1段階だけ。
    def stages(material_ms, recognition_ms, compression)
      vad_ms = compression ? compression[:input_ms] : recognition_ms
      after_pauses = compression && vad_ms - compression[:pauses_removed_ms]
      {
        compression_stages: compression ? compression[:stages] : [],
        vad_recognition_ms: vad_ms, vad_removed_ms: [ material_ms - vad_ms, 0 ].max,
        vad_reduction_percent: reduction(vad_ms, material_ms),
        pauses_removed_ms: compression&.dig(:pauses_removed_ms),
        pauses_reduction_percent: (reduction(after_pauses, vad_ms) if compression),
        stationary_removed_ms: compression&.dig(:stationary_removed_ms),
        stationary_reduction_percent: (reduction(after_pauses - compression[:stationary_removed_ms], after_pauses) if compression),
        analysis_ms: compression&.dig(:analysis_ms)
      }
    end

    # 送信バッチ単位：処理対象の長さ（AI認識用の範囲）と、区間の間に入れた空白。
    # audio_ms（既存）はバッチの時間軸全体の長さ。
    def batch(batch)
      parts = Array(batch.parts)
      recognition_ms = parts.sum { |part| part["end_ms"].to_i - part["start_ms"].to_i }
      material_ms = AiAudioSegment.where(id: batch.segment_ids).sum("end_ms - start_ms")
      { part_count: parts.size, material_ms: material_ms.to_i, recognition_ms: recognition_ms,
        gap_ms: [ batch.duration_ms - recognition_ms, 0 ].max }
    end

    # 試行ごとに Go が報告した送信量・処理時間。
    def sent(payload)
      return {} unless payload.is_a?(Hash)

      SENT_KEYS.each_with_object({}) do |key, result|
        value = payload[key]
        result[key.to_sym] = value if value.is_a?(Integer) && INTEGER_RANGE.cover?(value)
      end
    end

    # 区間単位（Whisper）：区間・AI認識用の範囲の長さ。
    def segment(segment)
      { material_ms: segment.end_ms - segment.start_ms, recognition_ms: RecognitionRanges.duration_ms(segment) }
    end

    # すべての区間の文字起こしが終わったら（成功・失敗とも）ジョブ単位の集計を 1 件残す。
    # 再試行で後から終わったときは、その時点の集計をもう 1 件残す（同じ内容なら残さない）。
    def transcription_finished!(job)
      states = AiAudioAnalysis.joins(:ai_audio_segment).where(ai_audio_segments: { ai_audio_job_id: job.id })
        .pluck(:transcription_state)
      return if states.empty? || states.size < job.ai_audio_segments.count || states.any? { |state| %w[queued running].include?(state) }

      details = summary(job, states)
      last = AiAuditEvent.where(audio_job_id: job.id, event: "audio_metrics").order(:id).last
      return if last && last.details == details.deep_stringify_keys

      AiAuditEvent.create!(organization_id: job.organization_id, actor_user_id: job.organization_membership.user_id,
        audio_job_id: job.id, event: "audio_metrics", operation: "transcription", details: details)
      Rails.logger.info({ event: "audio_metrics.summary", organization_id: job.organization_id, audio_job_id: job.id, **details }.to_json)
    end

    def summary(job, states)
      split_event = AiAuditEvent.where(audio_job_id: job.id, event: "completed", operation: "split").order(:id).last
      reported = (split_event&.details || {}).slice("source_duration_ms", "detection", "detect_ms", "encode_ms", "preprocessing_ms")
        .symbolize_keys
      file = split(job, reported.slice(:source_duration_ms, :detection, :detect_ms, :encode_ms))
        .merge((split_event&.details || {}).slice(*STAGE_KEYS, "preprocessing_ms").symbolize_keys)
      method = job.processing_options&.fetch("transcription", nil) == "browser" ? "browser" : job.cloud_transcription_provider
      # 端末の文字起こしは区間全体を読む。クラウドは AI認識用の範囲だけを送る。
      logical_ms = method == "browser" ? file[:material_ms] : file[:recognition_ms]
      gap_ms = job.batch_transcription? ? job.ai_audio_transcription_batches.sum { |batch| batch(batch)[:gap_ms] } : 0
      sent = sent_totals(job)
      file.merge(
        transcription_method: method,
        succeeded_count: states.count("succeeded"), failed_count: states.count("failed"),
        logical_input_ms: logical_ms, gap_ms: gap_ms,
        sent_audio_ms: (sent[:sent_audio_ms] if method != "browser"),
        send_attempts: (sent[:attempts] if method != "browser"),
        sent_to_logical_ratio_percent: (percent(sent[:sent_audio_ms], logical_ms) if method != "browser"),
        transcription_prepare_ms: sent[:prepare_ms], transcribe_ms: sent[:transcribe_ms]
      ).compact
    end

    # 文字起こしの各試行で提供元へ送った長さ・処理時間の累積。複数バッチを1回で送った要求の処理時間は
    # 各バッチに付くので、同じ要求（dispatch_id）は1回だけ数える。
    def sent_totals(job)
      events = AiAuditEvent.where(audio_job_id: job.id, operation: "transcription")
        .where("(details ->> 'sent_audio_ms') IS NOT NULL OR (details ->> 'transcribe_ms') IS NOT NULL").order(:id)
      requests = {}
      totals = { sent_audio_ms: 0, attempts: 0, prepare_ms: 0, transcribe_ms: 0 }
      events.each do |event|
        details = event.details
        sent = details["sent_audio_ms"].to_i
        totals[:sent_audio_ms] += sent
        totals[:attempts] += 1 if sent.positive?
        key = details["dispatch_id"] || "event-#{event.id}"
        next if requests[key]

        requests[key] = true
        totals[:prepare_ms] += details["render_ms"].to_i + details["prepare_ms"].to_i
        totals[:transcribe_ms] += details["transcribe_ms"].to_i
      end
      totals
    end

    # 1 - after / before を百分率（小数1桁）で。比べられないときは nil。
    def reduction(after, before)
      return unless after.is_a?(Integer) && before.is_a?(Integer) && before.positive?

      ((1 - after.fdiv(before)) * 100).round(1)
    end

    def percent(part, whole)
      return unless part.is_a?(Integer) && whole.is_a?(Integer) && whole.positive?

      (part.fdiv(whole) * 100).round(1)
    end
  end
end
