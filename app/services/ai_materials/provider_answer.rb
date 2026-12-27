module AiMaterials
  # 提供元が返した生の応答から、応答に書かれている状態・トークン数・文章を読む。
  #
  # 記録と表示のためだけに使い、応答を採用するかの判断には使わない（それは Gateway が行う）。知らない形の応答や
  # 読めない JSON では nil を返し、推測で埋めない。
  module ProviderAnswer
    STATE = /\A[A-Za-z_]{1,64}\z/

    module_function

    # @param body [String] 受け取ったままの応答
    # @return [Hash, nil] JSON の object でなければ nil
    def parse(body)
      answer = JSON.parse(body.to_s)
      answer if answer.is_a?(Hash)
    rescue JSON::ParserError, EncodingError
      nil
    end

    # @return [Hash] provider_state・input_tokens・output_tokens のうち、応答にあったもの
    def observed(answer)
      return {} unless answer

      usage = hash(answer["usage"])
      metadata = hash(answer["usageMetadata"])
      state = answer["status"] || hash(Array(answer["candidates"]).first)["finishReason"]
      { "provider_state" => (state if state.is_a?(String) && state.match?(STATE)),
        "input_tokens" => count(usage["total_input_tokens"] || metadata["promptTokenCount"]),
        "output_tokens" => count(usage["total_output_tokens"] || metadata["candidatesTokenCount"]) }.compact
    end

    # 応答に含まれる文章。文章を持たない種類の応答（意思決定モデル）や、読めない応答では nil。
    def text(answer)
      return unless answer
      return answer["text"] if answer["text"].is_a?(String)

      if answer["steps"].is_a?(Array)
        contents = answer["steps"].grep(Hash).select { |step| step["type"] == "model_output" }.flat_map { |step| Array(step["content"]).grep(Hash) }
        texts = contents.select { |content| content["type"] == "text" }
      elsif answer["candidates"].is_a?(Array)
        texts = Array(hash(hash(answer["candidates"].first)["content"])["parts"]).grep(Hash)
      end
      texts&.filter_map { |part| part["text"] if part["text"].is_a?(String) }&.join
    end

    def hash(value)
      value.is_a?(Hash) ? value : {}
    end

    def count(value)
      value if value.is_a?(Integer) && value.between?(0, 1_000_000_000)
    end
  end
end
