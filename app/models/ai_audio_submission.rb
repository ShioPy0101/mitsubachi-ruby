# 利用者が明示的に開始した1回のAI素材整理。音声ごとのジョブを束ねる。
#
# processing_mode と一括処理の値は開始時点のもので、後からポリシーを変えても変わらない。
# 実行の可否（AIの利用停止・所属の停止）は、これまでどおり処理のたびに今のポリシーで確認する。
# 進み具合は列に持たず、ジョブの状態から求める（SubmissionProgress）。二重に管理して食い違わせないため。
class AiAudioSubmission < ApplicationRecord
  enum :processing_mode, { drive: "drive", batch: "batch" }

  belongs_to :organization
  belongs_to :organization_membership
  has_many :ai_audio_jobs, dependent: :restrict_with_error
  has_many :push_deliveries, dependent: :delete_all

  # 終わったことをまだ知らせていない処理。利用枠を待つ処理も翌日までには動くので、長く残るのは人が止めたものだけ。
  # 定期的に調べる件数が増え続けないよう、古いものは除く。
  scope :awaiting_completion_notice, -> { where(completion_notified_at: nil, started_at: 30.days.ago..) }

  validates :submission_id, :started_at, presence: true
  validates :submission_id, uniqueness: { scope: :organization_membership_id }
end
