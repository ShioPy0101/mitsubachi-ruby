module AiMaterials
  # 途中で終わった応答や、モデルの異常反復を含む応答から、Go が何を除き、どこの文字起こしが欠けているかの記録。
  #
  # 判定は Go だけが行い、ここでは保存と読み出しだけを行う。受け取った応答（response と生の応答のファイル）は
  # 変えずに残し、加工の記録は別の場所に持つ。
  #   要求（ai_audio_transcription_requests.recovery）… 除いた反復と、バッチごとの採用の結果
  #   バッチ（results の recovery）                  … そのバッチで欠けている元音声の範囲と、文のつながらない語
  #
  # 欠けている範囲は「発話が無い」のではなく「分からない」。無音として扱わないために、読む側は missing を確かめる。
  module TranscriptRecovery
    STATUSES = %w[complete partial missing].freeze
    CODE = /\A[a-z_]{1,64}\z/
    MAX_REPETITIONS = 1_000
    MAX_PATTERN_WORDS = 128
    MAX_RANGES = 10_000
    # これより短く欠けているだけの素材は、欠けているとは示さない（語の終わりは素材の終わりと一致しない）。Go と同じ値。
    NOTICEABLE_MS = 1_000
    COUNTS = %w[first_index last_index repeats removed_words timed_words short_words].freeze

    module_function

    # 要求に残す記録。答えの保存を妨げないよう、形の合わないものは拒まずに捨てる。
    # バッチは要求の中の位置で届くので、応答の unplaced と同じく id に直す。
    #
    # @param ids [Array<Integer>] 要求に載せたバッチ（要求の中の順）
    # @return [Hash, nil]
    def request(value, ids)
      return unless value.is_a?(Hash) && value["repetitions"].is_a?(Array) && value["batches"].is_a?(Array)

      repetitions = value["repetitions"].first(MAX_REPETITIONS).filter_map { |item| repetition(item, ids) }
      batches = value["batches"].filter_map do |item|
        share = batch(item)
        next unless share && (id = batch_id(item["batch"], ids))

        { "batch_id" => id, "words" => count(item["words"]), **share.except("gaps") }.compact
      end
      { "provider_state" => (value["provider_state"] if value["provider_state"].to_s.match?(ProviderAnswer::STATE)),
        "pieces_before" => count(value["pieces_before"]), "pieces_after" => count(value["pieces_after"]),
        "repetitions" => repetitions, "batches" => batches }.compact
    end

    # バッチの結果・失敗に残す記録。
    #
    # @return [Hash, nil] status・reasons・missing（元音声の [開始, 終了]）・gaps（前の語とつながらない語の番号。0始まり）
    def batch(value)
      return unless value.is_a?(Hash) && STATUSES.include?(value["status"])

      missing = list(value["missing"]).first(MAX_RANGES).filter_map do |range|
        from, to = range.values_at("start_ms", "end_ms") if range.is_a?(Hash)
        [ from, to ] if from.is_a?(Integer) && to.is_a?(Integer) && from >= 0 && to > from
      end
      { "status" => value["status"], "reasons" => codes(value["reasons"]), "missing" => missing,
        "gaps" => list(value["gaps"]).select { |gap| gap.is_a?(Integer) && gap.positive? }.first(MAX_RANGES) }
    end

    # 監査に残す要点。
    def facts(share)
      return {} if share.nil? || share["status"] == "complete"

      { transcript_recovery: share["status"], transcript_missing_reasons: share["reasons"], transcript_missing_ms: duration(share["missing"]) }
    end

    # この録音で、文字起こしが欠けている元音声の範囲。結果を採用したバッチの分だけ。失敗したバッチの素材は、
    # 文字起こしの失敗として別に扱われる。
    def missing_ranges(job)
      shares(job).flat_map { |_parts, share| share["missing"] }.sort
    end

    # 素材の中に、文字起こしの欠けた音声があるか。
    def missing?(segment, ranges)
      length = segment.end_ms - segment.start_ms
      lost = ranges.sum { |from, to| [ [ to, segment.end_ms ].min - [ from, segment.start_ms ].max, 0 ].max }
      lost.positive? && lost >= [ NOTICEABLE_MS, length / 2 ].min
    end

    # 間の文字起こしを除いたため、前の語とつながらない語。録音の語の並び（origin_ms・position）で表す。
    def gap_positions(job)
      shares(job).flat_map { |parts, share| share["gaps"].map { |index| [ parts.first.fetch("source_start_ms"), index + 1 ] } }
    end

    def shares(job)
      job.ai_audio_transcription_batches.where(state: "completed").where("jsonb_exists(results, 'recovery')")
        .pluck(:parts, Arel.sql("results -> 'recovery'"))
    end

    def duration(ranges)
      ranges.sum { |from, to| to - from }
    end

    def repetition(item, ids)
      return unless item.is_a?(Hash) && item["pattern"].is_a?(Array)

      numbers = COUNTS.to_h { |key| [ key, count(item[key]) ] }
      return unless numbers.values.all?

      { **numbers, "pattern" => item["pattern"].first(MAX_PATTERN_WORDS).grep(String), "reasons" => codes(item["reasons"]),
        "provider_start_ms" => count(item["provider_start_ms"]), "provider_end_ms" => count(item["provider_end_ms"]),
        "batch_ids" => list(item["batches"]).filter_map { |index| batch_id(index, ids) } }.compact
    end

    def batch_id(index, ids)
      ids[index] if index.is_a?(Integer) && index.between?(0, ids.size - 1)
    end

    def codes(value)
      list(value).grep(CODE)
    end

    def list(value)
      value.is_a?(Array) ? value : []
    end

    def count(value)
      value if value.is_a?(Integer) && value.between?(0, 1_000_000_000)
    end
  end
end
