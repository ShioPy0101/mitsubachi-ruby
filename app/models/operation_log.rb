class OperationLog < ApplicationRecord
  ACTOR_KINDS = %w[user external_share anonymous].freeze
  RESULTS = %w[success failure denied].freeze

  belongs_to :organization, optional: true
  belongs_to :actor_user, class_name: "User", optional: true
  belongs_to :actor_external_share, class_name: "ExternalShare", optional: true

  # 操作時の権限が分かる場合は、その値を優先する。
  # 旧履歴の権限は不明なので、現在または role 変更履歴から system_admin と分かる
  # 実行者の操作は安全側に倒して非公開にする。監査ログ自体は変更しない。
  scope :visible_to, lambda { |viewer|
    next all if viewer&.system_admin?

    where(<<~SQL.squish, User.roles.fetch("system_admin"))
      operation_logs.metadata ->> 'actor_system_admin' = 'false'
      OR (
        operation_logs.metadata ->> 'actor_system_admin' IS NULL
        AND NOT EXISTS (
          SELECT 1 FROM users
          WHERE users.id = operation_logs.actor_user_id AND users.role = ?
        )
        AND NOT EXISTS (
          SELECT 1 FROM operation_logs AS role_changes
          WHERE role_changes.target_type = 'User'
            AND role_changes.target_id = operation_logs.actor_user_id
            AND role_changes.operation_type = 'user.updated'
            AND role_changes.result = 'success'
            AND (
              role_changes.change_set -> 'role' ->> 0 = 'system_admin'
              OR role_changes.change_set -> 'role' ->> 1 = 'system_admin'
            )
        )
      )
    SQL
  }

  before_validation :normalize_actor_kind

  validates :actor_kind, inclusion: { in: ACTOR_KINDS }
  validates :operation_type, :occurred_at, presence: true
  validates :result, inclusion: { in: RESULTS }
  validate :actor_matches_kind

  private

  def normalize_actor_kind
    self.actor_kind = "user" if actor_user_id.present?
    self.actor_kind = "external_share" if actor_external_share_id.present?
    self.actor_kind = "anonymous" if actor_kind.blank?
  end

  def actor_matches_kind
    case actor_kind
    when "user"
      errors.add(:actor_user, "を指定してください") if actor_user_id.nil?
      errors.add(:actor_external_share, "は指定できません") if actor_external_share_id.present?
    when "external_share"
      errors.add(:actor_external_share, "を指定してください") if actor_external_share_id.nil?
      errors.add(:actor_user, "は指定できません") if actor_user_id.present?
    when "anonymous"
      errors.add(:actor_user, "は指定できません") if actor_user_id.present?
      errors.add(:actor_external_share, "は指定できません") if actor_external_share_id.present?
    end
  end
end
