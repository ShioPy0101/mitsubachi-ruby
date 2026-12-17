# AI素材整理の利用許可・文字起こし方式・利用量制限をまとめたもの。
# 組織は1つのポリシーを参照し、ポリシーの変更は所属する全組織に即時に反映される。
class AiUsagePolicy < ApplicationRecord
  TRANSCRIPTION_METHODS = %w[browser whisper gemini none].freeze
  LIMIT_ATTRIBUTES = %w[cloud_audio_daily_ms cloud_audio_monthly_ms summary_daily_requests summary_monthly_requests].freeze

  has_many :organizations, dependent: :restrict_with_error

  validates :name, presence: true, length: { maximum: 100 }, uniqueness: true
  validates :ai_enabled, :cloud_correction, :usage_limits_enabled, inclusion: { in: [ true, false ] }
  validates :transcription_method, inclusion: { in: TRANSCRIPTION_METHODS }
  validate :correction_needs_transcription
  validates(*LIMIT_ATTRIBUTES, numericality: { only_integer: true, greater_than_or_equal_to: 0 }, allow_nil: true)
  validates :cloud_audio_daily_ms, :cloud_audio_monthly_ms, numericality: { less_than_or_equal_to: 2**53 - 1 }, allow_nil: true
  validates :summary_daily_requests, :summary_monthly_requests, numericality: { less_than_or_equal_to: 2**31 - 1 }, allow_nil: true

  before_destroy :keep_default_policy, prepend: true

  def self.default!
    find_by!(default_policy: true)
  end

  # 既存の処理（ジョブのスナップショット、Go への受け渡し）が使う形に変換する。
  def processing_options
    {
      "enabled" => ai_enabled,
      "transcription" => { "whisper" => "cloud", "gemini" => "cloud" }.fetch(transcription_method, transcription_method),
      "gemini" => ai_enabled && cloud_correction
    }
  end

  def cloud_transcription_provider
    transcription_method == "gemini" ? "gemini_transcribe" : "whisper"
  end

  # 判定に使う上限。制限が無効なら nil（集計も拒否もしない）。値が nil の期間は上限なし。
  def enforced_limits
    return unless usage_limits_enabled

    LIMIT_ATTRIBUTES.index_with { |attribute| public_send(attribute) }
  end

  def make_default!
    self.class.transaction do
      self.class.where(default_policy: true).where.not(id: id).lock.update_all(default_policy: false, updated_at: Time.current)
      update!(default_policy: true)
    end
  end

  def summary_json
    {
      id: id, name: name, ai_enabled: ai_enabled, transcription_method: transcription_method,
      cloud_correction: cloud_correction, usage_limits_enabled: usage_limits_enabled,
      limits: LIMIT_ATTRIBUTES.index_with { |attribute| public_send(attribute) },
      default_policy: default_policy, lock_version: lock_version
    }
  end

  private

  def correction_needs_transcription
    errors.add(:cloud_correction, "は文字起こしなしでは使えません") if cloud_correction && transcription_method == "none"
  end

  def keep_default_policy
    return unless default_policy

    errors.add(:base, "標準ポリシーは削除できません")
    throw :abort
  end
end
