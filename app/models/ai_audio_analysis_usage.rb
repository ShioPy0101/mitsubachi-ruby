class AiAudioAnalysisUsage < ApplicationRecord
  # 組織の利用量に数える状態。released は送らずに戻したもの。
  ACCOUNTED_STATES = %w[reserved consumed unknown].freeze

  belongs_to :ai_audio_analysis
  belongs_to :organization
  belongs_to :organization_membership

  # 組織の利用量として数える行。送ったか分からない失敗（unknown）は、同じ素材・同じ処理の後の試行
  # （予約・確定・unknown）があれば数えない。再試行や再開で同じ素材を何度も数えないため。後の試行が
  # 送られずに解放されたときは、前の unknown をまた数える。上限の判定と利用実績の表示は、どちらもこれを使う。
  scope :counted, -> {
    where(state: ACCOUNTED_STATES).where(<<~SQL.squish)
      ai_audio_analysis_usages.state <> 'unknown' OR NOT EXISTS (
        SELECT 1 FROM ai_audio_analysis_usages AS later
        WHERE later.ai_audio_analysis_id = ai_audio_analysis_usages.ai_audio_analysis_id
          AND later.operation = ai_audio_analysis_usages.operation
          AND later.state IN ('reserved', 'consumed', 'unknown')
          AND later.id > ai_audio_analysis_usages.id)
    SQL
  }
  # 期間に数える時刻。受け付けた時刻（無ければ予約した時刻）。
  scope :accounted_since, ->(time) { where("COALESCE(ai_audio_analysis_usages.admitted_at, ai_audio_analysis_usages.created_at) >= ?", time) }

  # 組織の処理ごとの期間の合計。attribute は文字起こしなら audio_ms、補正・要約なら request_count（素材数）。
  def self.period_totals(organization_id, operation, attribute, starts)
    scope = counted.where(organization_id: organization_id, operation: operation)
    starts.transform_values { |start| scope.accounted_since(start).sum(attribute) }
  end
end
