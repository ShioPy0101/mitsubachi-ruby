# 組織（テナント）作成の予約。admin_name は管理者だけが見る名称。organization_name は最初の組織名で、
# 指定が無ければ招待コードの利用者の表示名から決める。どちらでも、作成後に組織の管理者が変更できる。
#
# AI の設定・保存容量などの値は写さず、選んだポリシーを参照する。テナントを作るときのポリシーの値が適用される。
class OrganizationReservation < ApplicationRecord
  belongs_to :ai_usage_policy
  belongs_to :created_by_user, class_name: "User"
  belongs_to :organization, optional: true
  # セルフサービス型招待リンクから作ったテナントの記録では、リンクと登録者の両方が入る。個別の予約ではどちらも nil。
  belongs_to :organization_signup_link, optional: true
  belongs_to :registrant_user, class_name: "User", optional: true
  has_many :organization_invites, dependent: :restrict_with_error

  # 管理者が1件ずつ作る予約。リンクからの記録には招待コードも取り消しも無いので、予約の管理では扱わない。
  scope :individual, -> { where(organization_signup_link_id: nil) }

  normalizes :admin_name, with: ->(value) { value.strip }
  normalizes :organization_name, with: ->(value) { value.strip.presence }
  validates :admin_name, presence: { message: "管理用名称を入力してください" }, length: { maximum: 100, message: "管理用名称は100文字以内で入力してください" }
  validates :organization_name, length: { maximum: 100, message: "組織名は100文字以内で入力してください" }

  # 作る（作った）組織の名前。user が分からず、名前の指定も無い間は nil。
  def tenant_name(user = nil)
    return organization.name if organization
    return organization_name if organization_name
    return unless user

    user.display_name.present? ? "#{user.display_name}の組織" : "新しい組織"
  end

  # 監査ログの対象名。
  def name
    admin_name
  end

  def status
    return "completed" if completed_at?
    return "cancelled" if cancelled_at?

    "pending"
  end

  # 使われていない招待コードを無効にする。予約の行をロックした後に呼ぶこと。
  def revoke_unused_invites!(now)
    organization_invites.where(used_at: nil, revoked_at: nil).order(:id).lock.each { |invite| invite.update!(revoked_at: now) }
  end

  def pending?
    status == "pending"
  end
end
