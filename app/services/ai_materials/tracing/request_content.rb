module AiMaterials
  module Tracing
    # 1回の呼び出しの中身を、段階を分けて返す。開いた段階だけを読む。
    #
    #   request … 提供元へ送った本文
    #   raw     … 提供元から受け取ったままの応答
    #   parsed  … Gateway が解析・変換した応答
    #   text    … 応答に含まれる文章
    #
    # 残っていない段階は、別の段階で埋めずに、残っていない理由を返す。解析済みのデータを生の応答として見せると、
    # 解析で失われたものに気づけないため。
    class RequestContent
      PARTS = %w[request raw parsed text].freeze

      # @param row [Hash] RequestIndex の行
      def initialize(row)
        @row = row
      end

      # @return [Hash] available と、available なら format・content・bytes・characters（text では basis と repetition も）、
      #   そうでなければ reason
      def read(part)
        case part
        when "request" then request_body
        when "raw" then raw
        when "parsed" then parsed
        when "text" then text
        else raise ArgumentError
        end
      end

      # 段階ごとの保存の有無。詳細を開くたびに巨大な応答を解析・整形しないよう、あるかどうかだけを確かめる。
      def availability
        { "request" => post&.key?("body") ? { available: true } : request_body,
          "raw" => raw_body ? { available: true, bytes: raw_body.bytesize, characters: raw_body.length } : raw,
          "parsed" => record&.response ? { available: true } : parsed,
          "text" => record&.response || raw_body ? { available: true } : text }
      end

      private

      def request_body
        return missing(transcription? ? "audio_not_stored" : "not_recorded") unless post&.key?("body")

        json(post["body"])
      end

      def raw
        body = raw_body
        return missing(raw_missing_reason) unless body

        found(body, format: ProviderAnswer.parse(body) ? "json" : "text")
      end

      def parsed
        return json(record.response) if record&.response
        return missing("refused_by_gateway") if @row["verdict"] == "unusable"
        return missing("no_answer") if %w[no_answer provider_error].include?(@row["verdict"])

        # 補正・意思決定・要約の解析結果は、採用した分だけが処理の記録に入る。変換後の応答そのものは残していない。
        missing("only_adopted_result_stored")
      end

      def text
        if record&.response
          content = Array(record.response["pieces"]).filter_map { |piece| piece["text"] if piece.is_a?(Hash) }.join
          return found(content, format: "text", basis: "gateway_pieces", repetition: RepeatedText.summary(content))
        end
        body = raw_body
        return missing(raw_missing_reason) unless body

        content = ProviderAnswer.text(ProviderAnswer.parse(body))
        return missing("no_text_in_answer") unless content

        found(content, format: "text", basis: "raw_answer", repetition: RepeatedText.summary(content))
      end

      def raw_body
        return @raw_body if defined?(@raw_body)

        @raw_body = record ? record.unusable&.fetch("body", nil) : (post&.fetch("response", nil) || refused_answer || retained_answer)
      end

      def raw_missing_reason
        return "no_answer" if @row["verdict"] == "no_answer"
        return "error_body_not_stored" if @row["verdict"] == "provider_error"
        return "too_large" if post&.fetch("response_omitted", nil) == "too_large"

        transcription? && @row["verdict"] == "answered" ? "success_not_stored" : "not_recorded"
      end

      def transcription?
        @row["operation"] == "transcription"
      end

      def record
        return unless @row["source"] == "request"

        @record ||= AiAudioTranscriptionRequest.find(@row["source_id"])
      end

      def event
        @event ||= AiAuditEvent.find(@row["source_id"])
      end

      def post
        return unless @row["source"] == "post"

        @post ||= Array(event.details["provider_posts"])[@row["call_index"]].then { |value| value.is_a?(Hash) ? value : {} }
      end

      # 全体補正で使えなかった応答は、POST とは別のイベントに残る。答えを得たのは 2xx の呼び出しだけ。
      def refused_answer
        return unless @row["gateway_request_id"] && @row["provider_status"].to_i.between?(200, 299)

        AiAuditEvent.where(gateway_request_id: @row["gateway_request_id"], event: "provider_response").order(:id)
          .pick(Arel.sql("details ->> 'provider_response'"))
      end

      # 素材ごとの処理で使えなかった応答は、解析の行に最後の1件だけが残る。後の失敗で上書きされるので、
      # この失敗と同じ transaction で書いたものに限る。
      def retained_answer
        return if record || event.analysis_id.nil? || @row["verdict"] != "unusable"

        retained = AiAudioAnalysis.find_by(id: event.analysis_id)&.retained_response
        return unless retained.is_a?(Hash) && retained["operation"] == event.operation && retained["provider_response"].is_a?(String)

        recorded_at = Time.iso8601(retained["recorded_at"].to_s)
        retained["provider_response"] if (recorded_at - event.created_at).abs < 5
      rescue ArgumentError
        nil
      end

      def json(value)
        found(JSON.pretty_generate(value), format: "json")
      end

      def found(content, **attributes)
        { available: true, content: content, bytes: content.bytesize, characters: content.length, **attributes }
      end

      def missing(reason)
        { available: false, reason: reason }
      end
    end
  end
end
