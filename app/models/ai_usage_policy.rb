# AI素材整理の利用許可・文字起こし方式・利用量制限をまとめたもの。
# 組織は1つのポリシーを参照し、ポリシーの変更は所属する全組織に即時に反映される。
class AiUsagePolicy < ApplicationRecord
  TRANSCRIPTION_METHODS = %w[browser whisper gemini none].freeze
  LIMIT_ATTRIBUTES = %w[cloud_audio_daily_ms cloud_audio_monthly_ms summary_daily_requests summary_monthly_requests].freeze

  has_many :organizations, dependent: :restrict_with_error

  # 管理画面にそのまま出すので、項目名を付けずに読める日本語の文にする（error_messages）。
  validates :name, presence: { message: "名前を入力してください" },
    length: { maximum: 100, message: "名前は100文字以内で入力してください" },
    uniqueness: { message: "同じ名前のポリシーがあります" }
  validates :ai_enabled, :cloud_correction, :proper_noun_correction, :usage_limits_enabled, inclusion: { in: [ true, false ], message: "設定値が不正です" }
  validates :transcription_method, inclusion: { in: TRANSCRIPTION_METHODS, message: "文字起こし方式が不正です" }
  validate :correction_needs_transcription
  validate :proper_nouns_need_correction
  validate :valid_audio_split_settings
  validates(*LIMIT_ATTRIBUTES, numericality: { only_integer: true, greater_than_or_equal_to: 0,
    message: "利用量の上限は0以上の整数で指定してください" }, allow_nil: true)
  validates :cloud_audio_daily_ms, :cloud_audio_monthly_ms, numericality: { less_than_or_equal_to: 2**53 - 1,
    message: "利用量の上限が大きすぎます" }, allow_nil: true
  validates :summary_daily_requests, :summary_monthly_requests, numericality: { less_than_or_equal_to: 2**31 - 1,
    message: "利用量の上限が大きすぎます" }, allow_nil: true

  before_destroy :keep_default_policy, :keep_assigned_policy, prepend: true

  def error_messages
    errors.map(&:message).uniq
  end

  def self.default!
    find_by!(default_policy: true)
  end

  # 既存の処理（ジョブのスナップショット、Go への受け渡し）が使う形に変換する。
  def processing_options
    options = {
      "enabled" => ai_enabled,
      "transcription" => { "whisper" => "cloud", "gemini" => "cloud" }.fetch(transcription_method, transcription_method),
      "gemini" => ai_enabled && cloud_correction
    }.merge(audio_split_settings)
    # naming_only などと同じく、有効なときだけ付ける。この設定ができる前のジョブと同じく、ないことは無効を表す。
    options["gemini"] && proper_noun_correction ? options.merge("proper_noun_correction" => true) : options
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
      cloud_correction: cloud_correction, proper_noun_correction: proper_noun_correction, usage_limits_enabled: usage_limits_enabled,
      limits: LIMIT_ATTRIBUTES.index_with { |attribute| public_send(attribute) },
      audio_split_settings: audio_split_settings, default_policy: default_policy, lock_version: lock_version
    }
  end

  private

  def valid_audio_split_settings
    self.audio_split_settings = AiMaterials::ProcessingOptions.validate_split_settings!(audio_split_settings)
  rescue AiMaterials::ProcessingOptions::Invalid
    errors.add(:audio_split_settings, "音声分割の設定を確認してください")
  end

  def correction_needs_transcription
    errors.add(:cloud_correction, "クラウド補正・自動命名は、文字起こしなしでは使えません") if cloud_correction && transcription_method == "none"
  end

  def proper_nouns_need_correction
    errors.add(:proper_noun_correction, "固有名詞補正は、クラウド補正・自動命名を使わないときは使えません") if proper_noun_correction && !cloud_correction
  end

  def keep_default_policy
    return unless default_policy

    errors.add(:base, "標準ポリシーは削除できません")
    throw :abort
  end

  def keep_assigned_policy
    return unless organizations.exists?

    errors.add(:base, "組織が所属しているポリシーは削除できません。先に別のポリシーへ移してください")
    throw :abort
  end
end
