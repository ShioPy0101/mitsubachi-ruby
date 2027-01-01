# AI素材整理の利用許可・文字起こし方式・利用量制限をまとめたもの。
# 組織は1つのポリシーを参照し、ポリシーの変更は所属する全組織に即時に反映される。
class AiUsagePolicy < ApplicationRecord
  TRANSCRIPTION_METHODS = %w[browser whisper gemini none].freeze
  # 処理を始める入口。drive はドライブ統合型、batch は一括処理型。
  PROCESSING_MODES = %w[drive batch].freeze
  # 上限に達した処理を回復まで待たせる利用量（文字起こしの時間・補正の素材数）。
  ALLOCATION_LIMIT_ATTRIBUTES = %w[cloud_audio_daily_ms cloud_audio_monthly_ms summary_daily_requests summary_monthly_requests].freeze
  # 一括処理の1日の実行回数。受け付けるかだけを決め、受け付けた後の処理は待たせない。
  SUBMISSION_LIMIT_ATTRIBUTE = "batch_daily_submission_limit"
  LIMIT_ATTRIBUTES = [ *ALLOCATION_LIMIT_ATTRIBUTES, SUBMISSION_LIMIT_ATTRIBUTE ].freeze
  # Web API の JSON で正確に扱える整数の上限。容量の方針ではない。
  MAXIMUM_STORAGE_LIMIT_BYTES = 2**53 - 1
  # 一括処理型の設定と、受け付ける範囲。値そのものはポリシーで変える。ここにあるのは提供元と内部 API の
  # 物理的な制約（1リクエストは1時間未満、1回の貸し出しは MAX_LEASE 件まで）と、入力ミスを防ぐ幅だけ。
  BATCH_SETTING_RANGES = {
    "max_sources" => AiMaterials::Limits::SOURCE_COUNT_RANGE,
    "request_max_audio_ms" => (60_000..AiMaterials::BatchTranscription::MAXIMUM_MS),
    "request_max_recordings" => (1..AiMaterials::BatchTranscription::MAX_LEASE),
    "preparation_timeout_ms" => (1.minute.in_milliseconds.to_i..1.day.in_milliseconds.to_i)
  }.freeze

  has_many :organizations, dependent: :restrict_with_error
  has_many :organization_reservations, dependent: :restrict_with_error
  has_many :organization_signup_links, dependent: :restrict_with_error

  # 管理画面にそのまま出すので、項目名を付けずに読める日本語の文にする（error_messages）。
  validates :name, presence: { message: "名前を入力してください" },
    length: { maximum: 100, message: "名前は100文字以内で入力してください" },
    uniqueness: { message: "同じ名前のポリシーがあります" }
  validates :ai_enabled, :drive_processing_enabled, :batch_processing_enabled, :cloud_correction, :proper_noun_correction,
    :auto_tagging, :usage_limits_enabled, :force_mp3_uploads, inclusion: { in: [ true, false ], message: "設定値が不正です" }
  validates :transcription_method, inclusion: { in: TRANSCRIPTION_METHODS, message: "文字起こし方式が不正です" }
  validate :correction_needs_transcription
  validate :proper_nouns_need_correction
  validate :tagging_needs_proper_nouns
  validate :valid_audio_split_settings
  validates(*LIMIT_ATTRIBUTES, numericality: { only_integer: true, greater_than_or_equal_to: 0,
    message: "利用量の上限は0以上の整数で指定してください" }, allow_nil: true)
  validates :cloud_audio_daily_ms, :cloud_audio_monthly_ms, numericality: { less_than_or_equal_to: 2**53 - 1,
    message: "利用量の上限が大きすぎます" }, allow_nil: true
  validates :summary_daily_requests, :summary_monthly_requests, :batch_daily_submission_limit, numericality: { less_than_or_equal_to: 2**31 - 1,
    message: "利用量の上限が大きすぎます" }, allow_nil: true

  # 保存容量は利用量制限（usage_limits_enabled）の対象にしない。AI を使わない組織にも効かせるため。
  validates :storage_limit_bytes, numericality: { only_integer: true, in: 0..MAXIMUM_STORAGE_LIMIT_BYTES,
    message: "保存容量の上限は0以上で指定してください" }, allow_nil: true
  BATCH_SETTING_RANGES.each do |setting, range|
    validates :"batch_#{setting}", numericality: { only_integer: true, in: range, message: "一括処理の設定が範囲外です" }
  end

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
    return options unless options["gemini"] && proper_noun_correction

    options = options.merge("proper_noun_correction" => true)
    auto_tagging ? options.merge("auto_tagging" => true) : options
  end

  # 処理の入口（AiAudioSubmission の processing_mode と同じ名前）を使えるか。利用許可そのものが無効なら、どちらも使えない。
  def processing_mode_enabled?(mode)
    return false unless ai_enabled

    case mode
    when "drive" then drive_processing_enabled
    when "batch" then batch_processing_enabled
    else false
    end
  end

  # 処理を始めた時点のポリシー。ポリシーは後から変更・削除でき、過去のジョブの機能がなぜ使われなかったか
  # （利用者が選ばなかったのか、組織で使えなかったのか）を今の値からは判断できないので、開始のときに写す。
  def run_snapshot
    { "id" => id, "name" => name, "transcription_method" => transcription_method, "cloud_correction" => cloud_correction,
      "proper_noun_correction" => proper_noun_correction, "auto_tagging" => auto_tagging, "audio_split_settings" => audio_split_settings }
  end

  def batch_settings
    BATCH_SETTING_RANGES.keys.index_with { |setting| public_send("batch_#{setting}") }
  end

  # 新しいポリシーの初期値。正は DB の既定値なので、画面にもここから渡す。
  def self.batch_setting_defaults
    BATCH_SETTING_RANGES.keys.index_with { |setting| column_defaults.fetch("batch_#{setting}") }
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
      id: id, name: name, ai_enabled: ai_enabled,
      drive_processing_enabled: drive_processing_enabled, batch_processing_enabled: batch_processing_enabled, transcription_method: transcription_method,
      cloud_correction: cloud_correction, proper_noun_correction: proper_noun_correction, auto_tagging: auto_tagging, usage_limits_enabled: usage_limits_enabled,
      limits: LIMIT_ATTRIBUTES.index_with { |attribute| public_send(attribute) },
      batch_settings: batch_settings, storage_limit_bytes: storage_limit_bytes, force_mp3_uploads: force_mp3_uploads,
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

  def tagging_needs_proper_nouns
    errors.add(:auto_tagging, "自動タグ付与は、固有名詞補正を使わないときは使えません") if auto_tagging && !proper_noun_correction
  end

  def keep_default_policy
    return unless default_policy

    errors.add(:base, "標準ポリシーは削除できません")
    throw :abort
  end

  def keep_assigned_policy
    if organizations.exists?
      errors.add(:base, "組織が所属しているポリシーは削除できません。先に別のポリシーへ移してください")
      throw :abort
    end
    if organization_signup_links.exists?
      errors.add(:base, "セルフサービス型招待リンクで使っているポリシーは削除できません")
      throw :abort
    end
    return unless organization_reservations.exists?

    errors.add(:base, "テナント作成予約で使っているポリシーは削除できません")
    throw :abort
  end
end
