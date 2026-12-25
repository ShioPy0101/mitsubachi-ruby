# テナント作成の予約。admin_name は管理者だけが見る名称、organization_name は利用者に提示する最初のテナント名。
#
# AI の設定・保存容量などの値は写さず、選んだポリシーを参照する。テナントを作るときのポリシーの値が適用される。
class OrganizationReservation < ApplicationRecord
  belongs_to :ai_usage_policy
  belongs_to :created_by_user, class_name: "User"
  belongs_to :organization, optional: true
  has_many :organization_invites, dependent: :restrict_with_error

  normalizes :admin_name, :organization_name, with: ->(value) { value.strip }
  validates :admin_name, presence: { message: "管理用名称を入力してください" }, length: { maximum: 100, message: "管理用名称は100文字以内で入力してください" }
  validates :organization_name, presence: { message: "テナント名を入力してください" }, length: { maximum: 100, message: "テナント名は100文字以内で入力してください" }

  # 監査ログの対象名。
  def name
    admin_name
  end

  def status
    return "completed" if completed_at?
    return "cancelled" if cancelled_at?

    "pending"
  end

  def pending?
    status == "pending"
  end
end
