module AiMaterials
  module Tracing
    # 1回の呼び出しの中身を、段階を分けて返す。開いた段階だけを読む。
    #
    #   request … 提供元へ送った本文
    #   raw     … 提供元から受け取ったままの応答
    #   parsed  … Gateway が解析・変換した応答
    #   text    … 応答に含まれる文章
    #   recovery … 応答から除いた異常反復と、バッチごとの採用の結果（反復した文を含む）
    #
    # 送信本文と生の応答は期限で消える（ContentRetention）。消したことと、保存していなかったことは別の理由で返す。
    #
    # 残っていない段階は、別の段階で埋めずに、残っていない理由を返す。解析済みのデータを生の応答として見せると、
    # 解析で失われたものに気づけないため。
    class RequestContent
      PARTS = %w[request raw parsed text recovery].freeze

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
        when "recovery" then recovery
        else raise ArgumentError
        end
      end

      # 段階ごとの保存の有無。詳細を開くたびに巨大な応答を解析・整形しないよう、あるかどうかだけを確かめる。
      def availability
        { "request" => post&.key?("body") ? { available: true, expires_at: expires_at(nil) } : request_body,
          "raw" => raw_availability,
          "parsed" => record&.response ? { available: true } : parsed,
          "text" => record&.response || raw_body ? { available: true } : text,
          "recovery" => record&.recovery ? { available: true } : recovery }
      end

      private

      def request_body
        return expired(post["body_expired_at"]) if post&.key?("body_expired_at")
        return missing(transcription? ? "audio_not_stored" : "not_recorded") unless post&.key?("body")

        json(post["body"])
      end

      def raw
        body = raw_body
        return raw_missing unless body

        found(body, format: ProviderAnswer.parse(body) ? "json" : "text")
      end

      def parsed
        return json(record.response) if record&.response
        return missing("refused_by_gateway") if @row["verdict"] == "unusable"
        return missing("no_answer") if %w[no_answer provider_error].include?(@row["verdict"])

        # 補正・意思決定・要約の解析結果は、採用した分だけが処理の記録に入る。変換後の応答そのものは残していない。
        missing("only_adopted_result_stored")
      end

      # 検出しなかったことと、検出を始める前の要求であることは、記録からは区別できない。
      def recovery
        return missing("nothing_removed") unless record&.recovery

        json(record.recovery)
      end

      def text
        if record&.response
          content = Array(record.response["pieces"]).filter_map { |piece| piece["text"] if piece.is_a?(Hash) }.join
          return found(content, format: "text", basis: "gateway_pieces", repetition: RepeatedText.summary(content))
        end
        body = raw_body
        return raw_missing unless body

        content = ProviderAnswer.text(ProviderAnswer.parse(body))
        return missing("no_text_in_answer") unless content

        found(content, format: "text", basis: "raw_answer", repetition: RepeatedText.summary(content))
      end

      def raw_body
        return @raw_body if defined?(@raw_body)

        @raw_body = record ? (record.unusable&.fetch("body", nil) || saved_answer&.then { |saved| ProviderAnswerFile.read(saved) }) : (post&.fetch("response", nil) || refused_answer || retained_answer)
      end

      # 採用した文字起こしの応答のファイル。詳細を開くだけでは読まず、控えに残る大きさを返す。
      def saved_answer
        record.raw_answer if record&.raw_answer&.key?("storage_key")
      end

      def raw_availability
        if saved_answer
          return missing("file_missing") unless ProviderAnswerFile.exist?(saved_answer)

          # ファイルは消さないので、期限は無い。
          return { available: true, bytes: saved_answer["bytes"] }
        end
        return raw unless raw_body

        { available: true, bytes: raw_body.bytesize, characters: raw_body.length, expires_at: expires_at(@row["verdict"]) }
      end

      def expires_at(verdict)
        ContentRetention.expires_at(@row["occurred_at"], verdict).utc.iso8601
      end

      def expired(at)
        { **missing("expired"), expired_at: at }
      end

      def raw_missing
        at = raw_expired_at
        at ? expired(at) : missing(raw_missing_reason)
      end

      def raw_expired_at
        return record.unusable&.fetch("body_expired_at", nil) if record

        post&.fetch("response_expired_at", nil) || refusal_event&.details&.fetch("provider_response_expired_at", nil) ||
          retained&.fetch("provider_response_expired_at", nil)
      end

      def raw_missing_reason
        return "file_missing" if saved_answer
        return "not_kept" if record&.raw_answer&.key?("omitted")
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
      # 1つの Gateway リクエストの最後の呼び出しの応答なので、それより前の呼び出しのものとしては返さない。
      def refused_answer
        refusal_event&.details&.fetch("provider_response", nil)
      end

      def refusal_event
        return @refusal_event if defined?(@refusal_event)

        last = @row["source"] != "post" || @row["call_index"] == @row["call_count"] - 1
        @refusal_event = if last && @row["gateway_request_id"] && @row["provider_status"].to_i.between?(200, 299)
          AiAuditEvent.where(gateway_request_id: @row["gateway_request_id"], event: "provider_response").order(:id).first
        end
      end

      # 素材ごとの処理で使えなかった応答は、解析の行に最後の1件だけが残る。後の失敗で上書きされるので、
      # この失敗と同じ transaction で書いたものに限る。
      def retained_answer
        value = retained&.fetch("provider_response", nil)
        value if value.is_a?(String)
      end

      def retained
        return @retained if defined?(@retained)

        @retained = find_retained
      end

      def find_retained
        return if record || event.analysis_id.nil? || @row["verdict"] != "unusable"

        value = AiAudioAnalysis.find_by(id: event.analysis_id)&.retained_response
        return unless value.is_a?(Hash) && value["operation"] == event.operation

        value if (Time.iso8601(value["recorded_at"].to_s) - event.created_at).abs < 5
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
