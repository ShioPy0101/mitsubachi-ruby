module AiMaterials
  # 1回の処理がテナントの利用量としてどれだけになるかを計算する（DB を読まず、副作用もない）。
  # 数え方はプロバイダーごとに違うので、無理に揃えない。上限の判定・予約・確定は UsageBudget が行う。
  # - Whisper（Workers AI）: 55秒ごとの要求に分けて送る。音声の長さに、要求ごとの継ぎ目（500 ms）を足して見積もり、
  #   Gateway が報告した実際の長さで確定する。
  # - Gemini の一括文字起こし: 区間の長さ。要求の数はテナントの利用量に入れない（バッチにまとめるのは内部の最適化）。
  # - 補正・要約: 素材1件につき1。まとめて送っても素材の数で数え、提供元への要求の数とは別のもの。
  module UsageMeasure
    WHISPER_MODEL = "@cf/openai/whisper-large-v3-turbo"
    SUMMARY_MODEL = "gemini-3.1-flash-lite"
    WHISPER_CHUNK_MS = 55_000
    WHISPER_BOUNDARY_MS = 500
    # Gateway precharges each attempt. At most six Agent requests use up to
    # 173,304 micro-USD each. The worker settles the reservation after success.
    SUMMARY_RESERVATION_MICRO_USD = 1_040_000

    module_function

    def whisper(duration_ms)
      requests = (duration_ms + WHISPER_CHUNK_MS - 1) / WHISPER_CHUNK_MS
      predicted = duration_ms + requests * WHISPER_BOUNDARY_MS
      { model: WHISPER_MODEL, audio_ms: predicted, request_count: requests,
        estimated_neurons: neurons(predicted), estimated_cost_micro_usd: cloud_cost(predicted) + requests }
    end

    # Gateway が報告した実際の長さと要求の数で、Whisper の予約を確定する値。
    def whisper_settled(duration_ms, requests)
      { audio_ms: duration_ms, request_count: requests,
        estimated_neurons: neurons(duration_ms), estimated_cost_micro_usd: cloud_cost(duration_ms) + requests }
    end

    def gemini_batch(duration_ms)
      { model: BatchTranscription::MODEL, audio_ms: duration_ms, request_count: 0, estimated_neurons: 0, estimated_cost_micro_usd: 0 }
    end

    def summary_item
      { model: SUMMARY_MODEL, audio_ms: 0, request_count: 1, estimated_cost_micro_usd: SUMMARY_RESERVATION_MICRO_USD }
    end

    def cloud_cost(duration_ms)
      (duration_ms * 520).fdiv(60_000).ceil
    end

    def neurons(duration_ms)
      (duration_ms * 4_663).fdiv(6_000_000).ceil
    end
  end
end
