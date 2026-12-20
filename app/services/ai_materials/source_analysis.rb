module AiMaterials
  # 命名のみのジョブは、元ファイルを範囲（区間）ごとに文字起こし・補正する。ファイルの解析結果は、
  # それらを順につないで1つの結果（AiAudioAnalysis#result_json と同じ形）にまとめる。
  module SourceAnalysis
    # 範囲の状態をまとめるときの優先順。1つでも失敗・処理中があればファイル全体もそうなる。
    # 文字起こしが空の範囲は要約しない（idle のまま）ので、成功を idle より優先する。
    STATE_ORDER = %w[failed running queued succeeded idle].freeze
    SUMMARY_TEXTS = %w[formatted_transcription corrected_transcription].freeze

    def self.result_json(job)
      segments = job.ai_audio_segments.order(:position).includes(:ai_audio_analysis).to_a
      texts = CollectionReview.final_texts(job.id)
      results = segments.filter_map { |segment| segment.ai_audio_analysis&.result_json(collection_transcription: texts[segment.id]) }
      return if results.empty?

      summaries = results.filter_map { |result| result[:summary] }
      {
        transcription_state: state(results, :transcription_state), transcription_method: first(results, :transcription_method),
        transcription_model: first(results, :transcription_model), transcription: join(results, :transcription),
        language: first(results, :language), transcription_invalid: results.any? { |result| result[:transcription_invalid] },
        summary_state: state(results, :summary_state), summary: summary(summaries, CollectionReview.document_summary(job.id)),
        corrected_transcription: join(results, :corrected_transcription),
        collection_transcription: results.filter_map { |result| transcript(result).presence }.join("\n").presence,
        summary_model: first(results, :summary_model), error_code: first(results, :error_code),
        transcribed_at: results.filter_map { |result| result[:transcribed_at] }.max,
        summarized_at: results.filter_map { |result| result[:summarized_at] }.max
      }
    end

    def self.summary(summaries, overview)
      return if summaries.empty?

      combined = SUMMARY_TEXTS.index_with { |key| summaries.filter_map { |summary| summary[key].presence }.join("\n") }
      combined["summary"] = overview.to_s
      combined.merge(
        "category" => summaries.filter_map { |summary| summary["category"].presence }.first.to_s,
        "keywords" => summaries.flat_map { |summary| Array(summary["keywords"]) }.uniq,
        "entities" => summaries.flat_map { |summary| Array(summary["entities"]) }.uniq,
        "correction_status" => summaries.all? { |summary| summary["correction_status"] == "applied" } ? "applied" : "not_applied"
      )
    end

    def self.transcript(result)
      result[:collection_transcription].presence || result[:corrected_transcription].presence || result[:transcription].to_s
    end

    def self.state(results, key)
      STATE_ORDER.find { |value| results.any? { |result| result[key] == value } }
    end

    def self.first(results, key)
      results.filter_map { |result| result[key] }.first
    end

    def self.join(results, key)
      results.filter_map { |result| result[key].presence }.join("\n").presence
    end
    private_class_method :summary, :state, :first, :join
  end
end
