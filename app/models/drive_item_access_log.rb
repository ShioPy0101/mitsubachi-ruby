class DriveItemAccessLog < ApplicationRecord
  ACTOR_KINDS = %w[user external_share anonymous].freeze
  ACTIONS = %w[preview download stream bulk_download download_folder download_audio_segments].freeze

  belongs_to :organization
  belongs_to :user, optional: true
  belongs_to :external_share, optional: true
  belongs_to :drive_item, optional: true

  scope :for_organization, ->(organization) { where(organization: organization) }
  scope :recent_stream_for, lambda { |organization:, user:, drive_item:, actor_system_admin:, since:|
    for_organization(organization)
      .where(user: user, drive_item: drive_item, action: "stream", actor_system_admin: actor_system_admin)
      .where("occurred_at >= ?", since)
  }

  # 閲覧者の現在の権限で見せてよい履歴に絞る。組織の境界は呼び出し側で別に限定する。
  # 権限を保存する前の履歴（NULL）は当時の権限が不明なので、現在の role から推測せず従来どおり見せる。
  scope :visible_to, lambda { |viewer|
    viewer&.system_admin? ? all : where(actor_system_admin: [ false, nil ])
  }

  # 組織管理では、システム管理者が閲覧する場合でも対象組織に所属しない実行者の履歴は表示しない。
  # 所属は表示名の公開範囲と同じく現在の active / suspended で判定し、当時の権限が不明な履歴は維持する。
  scope :visible_in_organization_management, lambda { |organization|
    member_ids = organization.organization_memberships.where(status: %i[active suspended]).select(:user_id)
    where(actor_system_admin: [ false, nil ]).or(where(user_id: member_ids))
  }

  validates :action, inclusion: { in: ACTIONS }
  validates :actor_kind, inclusion: { in: ACTOR_KINDS }
  validates :occurred_at, :ip_address, :request_id, presence: true
  validate :actor_matches_kind

  private

  def actor_matches_kind
    case actor_kind
    when "user"
      errors.add(:user, "を指定してください") if user_id.nil?
      errors.add(:external_share, "は指定できません") if external_share_id.present?
    when "external_share"
      errors.add(:external_share, "を指定してください") if external_share_id.nil?
      errors.add(:user, "は指定できません") if user_id.present?
    when "anonymous"
      errors.add(:user, "は指定できません") if user_id.present?
      errors.add(:external_share, "は指定できません") if external_share_id.present?
    end
  end
end
