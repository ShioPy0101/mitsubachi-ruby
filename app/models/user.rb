class User < ApplicationRecord
  enum :role, {
    member: 0,
    organization_admin: 1,
    system_admin: 2
  }

  has_many :organization_memberships,
           dependent: :destroy
  has_many :organizations,
           through: :organization_memberships

  # users.organization_id は organization_memberships への段階的移行中の互換カラムとして残す
  belongs_to :organization, optional: true

  # このユーザーに付与されたDrivePermission
  has_many :drive_permissions, dependent: :restrict_with_error

  # このユーザーがアクセス権を持つDriveItem
  has_many :drive_items, through: :drive_permissions

  # このユーザーが使用した招待コード
  has_many :organization_invites,
           foreign_key: :used_by_user_id,
           dependent: :restrict_with_error

  has_many :user_email_changes, dependent: :restrict_with_error
  has_many :created_external_shares,
           class_name: "ExternalShare",
           foreign_key: :created_by_user_id,
           dependent: :restrict_with_error

  scope :active, -> { where(suspended_at: nil) }
  scope :suspended, -> { where.not(suspended_at: nil) }
  # 招待で登録を申し込んだだけで、メール認証を終えたことが無い利用者。登録の完了は所属と、招待の利用者または
  # セルフサービス型招待リンクの登録者の両方に残るので、組織を抜けた利用者は含まない。
  scope :registration_incomplete, lambda {
    member.where.not(id: OrganizationMembership.select(:user_id))
          .where.not(id: OrganizationInvite.where.not(used_by_user_id: nil).select(:used_by_user_id))
          .where.not(id: OrganizationReservation.where.not(registrant_user_id: nil).select(:registrant_user_id))
  }

  devise :database_authenticatable,
         :registerable,
         :recoverable,
         :rememberable,
         :validatable

  before_validation :normalize_email
  before_validation :normalize_display_name

  validates :email, uniqueness: { case_sensitive: false }
  validates :display_name,
            length: { maximum: 100 },
            # 表示名の重複は組織の中でだけ確かめる。組織がまだ無い登録途中の利用者どうしは比べない。
            uniqueness: { scope: :organization_id, allow_blank: true, if: :organization_id? }
  validate :display_name_has_no_control_characters

  def safe_display_name
    display_name.presence || name.presence || "未設定ユーザー"
  end

  def pending_email_change
    user_email_changes.active.order(created_at: :desc).first
  end

  def active_membership_for(organization)
    organization_memberships.active.find_by(organization: organization)
  end

  def suspended?
    suspended_at.present?
  end

  private

  def normalize_email
    self.email = email.to_s.strip.downcase if email.present?
  end

  def normalize_display_name
    self.display_name = display_name.to_s.strip.presence if display_name.present?
  end

  def display_name_has_no_control_characters
    return if display_name.blank?
    return unless display_name.match?(/[[:cntrl:]]/)

    errors.add(:display_name, "に制御文字は使用できません")
  end
end
