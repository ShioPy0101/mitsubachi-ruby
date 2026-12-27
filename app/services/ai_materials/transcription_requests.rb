module AiMaterials
  # 一括文字起こしの要求と、その HTTP 2xx の答え。Go が答えを使う前に要求単位で1回だけ保存する。
  # 結合した要求でも答えは1行で、帰属の決まらない文字（unplaced）もここに1回だけ持つ。
  # 答えを得た後に処理が失敗して貸し出し直したバッチは、この答えを受け取って使い、プロバイダーへ送り直さない。
  module TranscriptionRequests
    UUID = /\A[0-9a-f-]{36}\z/i
    PIECE_KEYS = %w[text start_ms end_ms language timing_unreadable].freeze
    WORD_KEYS = %w[index text language provider_start_ms provider_end_ms timing_unreadable timing start_ms end_ms bound_start_ms bound_end_ms].freeze
    MAX_PARTS = 10_000
    MAX_VALIDATION_BYTES = 8.kilobytes

    module_function

    # Go が保存を頼んだ要求。バッチはすべて存在し、1つの組織のものであること。答えは捨てないので、
    # 貸し出しの切れたバッチがあっても保存し、貸し出し中のバッチだけをこの要求に結びつける。
    def record!(payload)
      invalid! unless payload.is_a?(Hash)
      leases = payload["leases"]
      invalid! unless leases.is_a?(Array) && leases.size.between?(1, BatchTranscription::MAX_LEASE) &&
        leases.all? { |lease| lease.is_a?(Hash) && lease["id"].is_a?(Integer) && lease["lease_token"].is_a?(String) }
      ids = leases.map { |lease| lease["id"] }
      invalid! unless ids.uniq.size == ids.size

      attributes = attributes!(payload, ids)
      raw_answer = ProviderAnswerFile.store(payload["answer_gzip"]) if attributes[:outcome] == "answered"
      saved = AiAudioTranscriptionBatch.transaction do
        batches = AiAudioTranscriptionBatch.where(id: ids).order(:id).lock.includes(:ai_audio_job).index_by(&:id)
        organizations = batches.values.map { |batch| batch.ai_audio_job.organization_id }.uniq
        invalid! unless batches.size == ids.size && organizations.size == 1

        request = AiAudioTranscriptionRequest.create!(organization_id: organizations.first, batch_ids: ids, raw_answer: raw_answer, **attributes)
        held = leases.filter_map do |lease|
          batch = batches.fetch(lease["id"])
          batch.id if batch.state == "running" && batch.lease_expires_at&.future? && batch.lease_token.present? &&
            ActiveSupport::SecurityUtils.secure_compare(batch.lease_token, lease["lease_token"])
        end
        AiAudioTranscriptionBatch.where(id: held).update_all(ai_audio_transcription_request_id: request.id, updated_at: Time.current)
        { id: request.id }
      end
    ensure
      # 控えの無いファイルを残さない。応答は Go がバッチの結果に載せて渡し直すので、失われない。
      ProviderAnswerFile.discard(raw_answer) unless saved
    end

    # 結果・失敗が指す要求。保存済みの要求の id か、Ruby が保存できなかったときに1つの結果に載せた要求そのもの。
    # 要求はこのバッチを含んでいること。
    def link(batch, payload)
      if (id = payload["transcription_request_id"]).is_a?(Integer)
        request = AiAudioTranscriptionRequest.find_by(id: id)
        invalid! unless request&.batch_ids&.include?(batch.id)
        request.id
      elsif (carried = payload["provider_request"]).is_a?(Hash)
        invalid! unless Array(carried["leases"]).any? { |lease| lease.is_a?(Hash) && lease["id"] == batch.id }
        record!(carried).fetch(:id)
      end
    end

    # 貸し出し直したバッチに渡す、保存済みの答え。読めた答えを得ていて、まだ完了していないバッチだけ。
    def saved_response(batch)
      request = batch.ai_audio_transcription_request
      return unless request&.outcome == "answered" && batch.state != "completed"

      position = request.batch_ids.index(batch.id)
      return unless position

      { id: request.id, position: position, batch_count: request.batch_ids.size, gateway_request_id: request.gateway_request_id,
        model: request.model, request_ms: request.request_ms, parts: request.parts, response: request.response }.compact
    end

    def attributes!(payload, ids)
      request_ms, parts = payload.values_at("request_ms", "parts")
      invalid! unless request_ms.is_a?(Integer) && request_ms.between?(0, BatchTranscription::MAXIMUM_MS + 60_000) &&
        parts.is_a?(Array) && parts.size.between?(1, MAX_PARTS)
      parts = parts.map do |part|
        invalid! unless part.is_a?(Hash) && part["batch"].is_a?(Integer) && part["batch"].between?(0, ids.size - 1)
        values = part.values_at("sent_start_ms", "sent_end_ms", "source_start_ms", "source_end_ms")
        invalid! unless values.all? { |value| value.is_a?(Integer) && value >= 0 } && values[1] > values[0] && values[3] > values[2]
        part.slice("batch", "sent_start_ms", "sent_end_ms", "source_start_ms", "source_end_ms")
      end
      dispatch, gateway_request = payload.values_at("dispatch_id", "gateway_request_id")
      common = { request_ms: request_ms, parts: parts, model: AnalysisWorker.model_name(payload["model"]),
        dispatch_id: (dispatch if dispatch.is_a?(String) && dispatch.match?(UUID)),
        gateway_request_id: (gateway_request if gateway_request.is_a?(String) && gateway_request.match?(UUID)) }
      response, unusable = payload.values_at("response", "unusable")
      if response.is_a?(Hash) && unusable.nil?
        common.merge(outcome: "answered", response: response!(response), unplaced: unplaced!(payload["unplaced"], ids),
          exchange: exchange(payload["exchange"]).presence, recovery: TranscriptRecovery.request(payload["recovery"], ids))
      elsif unusable.is_a?(Hash) && response.nil?
        unusable = unusable!(unusable)
        common.merge(outcome: "unusable", unusable: unusable, exchange: unusable_exchange(payload["exchange"], unusable))
      else
        invalid!
      end
    end

    def response!(response)
      pieces, no_speech, times = response.values_at("pieces", "no_speech", "provider_times")
      invalid! unless pieces.is_a?(Array) && pieces.size <= TranscriptWords::MAX_WORDS && [ true, false ].include?(no_speech) &&
        %w[provider gateway].include?(times) && pieces.all? { |piece| piece.is_a?(Hash) && piece["text"].is_a?(String) }
      # 途中で終わった応答（incomplete）を貸し出し直したバッチが使うとき、Go が同じ判定をするために要る。
      state = response["provider_state"]
      { "pieces" => pieces.map { |piece| piece.slice(*PIECE_KEYS) }, "no_speech" => no_speech, "provider_times" => times,
        "provider_state" => (state if state.is_a?(String) && state.match?(ProviderAnswer::STATE)) }.compact
    end

    def unplaced!(words, ids)
      return [] if words.nil?

      invalid! unless words.is_a?(Array) && words.size <= TranscriptWords::MAX_WORDS
      words.map do |word|
        from, to = word.is_a?(Hash) && word["batches"].is_a?(Array) ? word["batches"] : []
        invalid! unless word.is_a?(Hash) && word["text"].is_a?(String) && [ from, to ].all?(Integer) && from >= 0 && from <= to && to < ids.size
        word.slice(*WORD_KEYS).merge("batch_ids" => ids[from..to])
      end
    end

    def unusable!(unusable)
      status, code, body = unusable.values_at("provider_status", "failure_code", "body")
      invalid! unless status.is_a?(Integer) && status.between?(200, 299) && code.is_a?(String) && code.match?(/\A[a-z0-9_]{1,64}\z/) &&
        body.is_a?(String)
      { "provider_status" => status, "failure_code" => code, "body" => body }
    end

    # 追跡のための記録（送受信の時刻、提供元と Gateway のステータス、Gateway の検証理由）。答えの保存を
    # 妨げないよう、不正な項目は拒まずに捨てる。項目を送らない古い Go からの要求では空になる。
    def exchange(value)
      return {} unless value.is_a?(Hash)

      kept = { "provider_request_id" => (value["provider_request_id"] if value["provider_request_id"].to_s.match?(/\A[A-Za-z0-9_.:-]{1,128}\z/)),
        "provider_state" => (value["provider_state"] if value["provider_state"].is_a?(String) && value["provider_state"].match?(ProviderAnswer::STATE)),
        "validation" => (value["validation"] if storable_validation?(value["validation"])) }
      %w[sent_at responded_at].each { |key| kept[key] = iso_time(value[key]) }
      %w[provider_status gateway_status].each { |key| kept[key] = value[key] if value[key].is_a?(Integer) && value[key].between?(100, 599) }
      %w[input_tokens output_tokens].each { |key| kept[key] = ProviderAnswer.count(value[key]) }
      kept.compact
    end

    # NUL は jsonb に保存できず、答えの保存ごと失敗させるので除く。
    def storable_validation?(value)
      return false unless value.is_a?(Hash)

      json = value.to_json
      json.bytesize <= MAX_VALIDATION_BYTES && !json.include?("\\u0000")
    end

    # 使えなかった答えの要点。一覧が数MBの本文を読まずに済むよう、本文に書かれている状態とトークン数を写しておく。
    def unusable_exchange(value, unusable)
      ProviderAnswer.observed(ProviderAnswer.parse(unusable["body"]))
        .merge(exchange(value), "provider_status" => unusable["provider_status"], "failure_code" => unusable["failure_code"])
    end

    def iso_time(value)
      Time.iso8601(value).utc.iso8601(3) if value.is_a?(String)
    rescue ArgumentError
      nil
    end

    def invalid!
      raise BatchTranscription::InvalidResult
    end
  end
end
