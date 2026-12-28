class AiAudioAnalysisUsage < ApplicationRecord
  # 組織の利用量に数えうる状態。状態は提供元へ送ったかの実績を表す。released は送らずに戻したもの、
  # unknown は送った（または送ったか分からない）が、使える結果にならなかったもの。
  ACCOUNTED_STATES = %w[reserved consumed unknown].freeze

  belongs_to :ai_audio_analysis
  belongs_to :organization
  belongs_to :organization_membership

  # 組織の利用量として数える行。処理中の予約と、正常に終わって確定したものを数える。上限の判定と利用実績の表示は、
  # どちらもこれを使う。
  #
  # 失敗（unknown）は返還し、数えない。行は送信の実績と試行回数の上限のために残すので、状態ではなく
  # refund_on_failure で分ける。false は次の2つで、失敗しても数える。
  # - 返還を始める前に作られた行（過去の利用実績を変えない）。
  # - 送った後に利用者が元音声を取り下げて、結果を保存できなくなったもの。
  # 数える unknown も、同じ素材・同じ処理の後の試行を数えるなら数えない。再試行や再開で同じ素材を何度も数えないため。
  scope :counted, -> {
    where(state: ACCOUNTED_STATES).where(<<~SQL.squish)
      ai_audio_analysis_usages.state <> 'unknown' OR (NOT ai_audio_analysis_usages.refund_on_failure AND NOT EXISTS (
        SELECT 1 FROM ai_audio_analysis_usages AS later
        WHERE later.ai_audio_analysis_id = ai_audio_analysis_usages.ai_audio_analysis_id
          AND later.merged_from_id IS NOT DISTINCT FROM ai_audio_analysis_usages.merged_from_id
          AND later.operation = ai_audio_analysis_usages.operation
          AND (later.state IN ('reserved', 'consumed') OR (later.state = 'unknown' AND NOT later.refund_on_failure))
          AND later.id > ai_audio_analysis_usages.id))
    SQL
  }
  # 再試行の上限に数える試行。候補の結合で付け替えた行は、別の候補の試行なので数えない。
  scope :attempts, ->(operation) { where(operation: operation, merged_from_id: nil).where.not(state: "released") }
  # 期間に数える時刻。受け付けた時刻（無ければ予約した時刻）。
  scope :accounted_since, ->(time) { where("COALESCE(ai_audio_analysis_usages.admitted_at, ai_audio_analysis_usages.created_at) >= ?", time) }

  # 組織の処理ごとの期間の合計。attribute は文字起こしなら audio_ms、補正・要約なら request_count（素材数）。
  def self.period_totals(organization_id, operation, attribute, starts)
    scope = counted.where(organization_id: organization_id, operation: operation)
    starts.transform_values { |start| scope.accounted_since(start).sum(attribute) }
  end
end
