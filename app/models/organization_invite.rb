class OrganizationInvite < ApplicationRecord
  DEFAULT_TTL = 7.days
  MAX_TTL = 30.days

  enum :role, {
    member: 0,
    organization_admin: 1
  }

  # 参加先。既存の組織か、テナント作成の予約のどちらか1つ（DB の制約でも守る）。
  belongs_to :organization, optional: true
  belongs_to :organization_reservation, optional: true

  # この招待を使用したUser
  belongs_to :used_by_user, class_name: "User", optional: true

  belongs_to :invited_by_user, class_name: "User", optional: true

  # この招待を仮ユーザーとして使用するUser
  belongs_to :stand_by_user, class_name: "User", optional: true

  has_many :email_authentications, dependent: :restrict_with_error

  before_validation :normalize_email

  validates :code, presence: true, uniqueness: true
  validates :expires_at, presence: true
  validates :role, presence: true
  validate :single_destination

  def self.generate_code
    loop do
      code = SecureRandom.urlsafe_base64(18)
      return code unless exists?(code: code)
    end
  end

  # 招待コードを使う処理の始めに呼ぶ。組織作成の予約では、取り消しと再発行が予約 → 招待の順にロックする。
  # 招待から先に取ると互いに待ち合うので、使う側も同じ順で取る。参照先の予約は後から変わらない。
  def lock_for_use!
    organization_reservation&.lock!
    lock!
  end

  # この招待の利用でテナントを作るか。
  def tenant_creation?
    organization_reservation_id.present? || organization_reservation.present?
  end

  # 利用者に見せる参加先の名前。予約では、user が使ったときに作成される組織の名前。
  def destination_name(user = nil)
    tenant_creation? ? organization_reservation.tenant_name(user) : organization&.name
  end

  # 参加した（する）組織。予約では、テナントを作るまで nil。
  def destination_organization
    tenant_creation? ? organization_reservation.organization : organization
  end

  def status(now = Time.current)
    return "used" if accepted?
    return "revoked" if revoked?
    return "expired" if expires_at <= now
    return "verifying" if stand_by_user_id && stand_by_at && stand_by_at > Auth::MagicLinks::REGISTRATION_STAND_BY_WINDOW.ago(now)

    "unused"
  end

  def accepted?
    used_at.present?
  end

  def revoked?
    revoked_at.present?
  end

  private

  def single_destination
    errors.add(:base, "参加先の組織が正しくありません") unless organization.present? ^ organization_reservation.present?
  end

  def normalize_email
    self.email = email.to_s.strip.downcase.presence if email.present?
  end
end
