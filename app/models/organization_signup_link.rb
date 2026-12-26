# 公開して配布できる、セルフサービス型の招待リンク。新規の利用者が、それぞれ自分のテナントを1つ作る。
#
# 受付の可否と残り回数だけを受け持ち、利用者をどう認証したかは知らない。
# AI の設定・保存容量などの値は写さず、ポリシーを参照する。テナントを作るときのポリシーの値が適用される。
class OrganizationSignupLink < ApplicationRecord
  MAXIMUM_USES = 2**31 - 1
  MAXIMUM_CODE_BYTES = 128
  # 登録に使える認証方式。any はどちらでもよい。登録済みの利用者のログインは制限しない。
  REGISTRATION_METHODS = %w[any email x_twitter].freeze

  # 受付を停止している。reason は revoked・expired・exhausted か、認証方式が合わない method_not_allowed。
  class Unavailable < StandardError
    attr_reader :reason

    def initialize(reason)
      @reason = reason
      super("signup link is #{reason}")
    end
  end

  class Revoked < StandardError; end

  belongs_to :ai_usage_policy
  belongs_to :created_by_user, class_name: "User"
  # リンクから作ったテナントの記録。
  has_many :organization_reservations, dependent: :restrict_with_error
  has_many :email_authentications, dependent: :restrict_with_error

  normalizes :admin_name, with: ->(value) { value.strip }
  validates :code, presence: true, uniqueness: true
  validates :admin_name, presence: { message: "管理用名称を入力してください" }, length: { maximum: 100, message: "管理用名称は100文字以内で入力してください" }
  validates :remaining_uses, numericality: { only_integer: true, in: 0..MAXIMUM_USES,
    message: "残り利用可能回数は0以上の整数で指定してください" }, allow_nil: true

  validates :registration_method, inclusion: { in: REGISTRATION_METHODS, message: "登録方法を選択してください" }

  before_validation :assign_code, on: :create

  # 一覧の絞り込み。#status と同じ優先順位にする。
  scope :with_status, lambda { |status, now = Time.current|
    not_expired = "expires_at IS NULL OR expires_at > ?"
    case status
    when "revoked" then where.not(revoked_at: nil)
    when "expired" then where(revoked_at: nil).where("expires_at <= ?", now)
    when "exhausted" then where(revoked_at: nil, remaining_uses: 0).where(not_expired, now)
    when "active" then where(revoked_at: nil).where(not_expired, now).where("remaining_uses IS NULL OR remaining_uses > 0")
    else all
    end
  }

  # 招待コードと同じ URL で配るので、受け取ったコードがどちらのものかはここと OrganizationInvite の検索で決まる。
  def self.with_code(code)
    find_by(code: code) if code.is_a?(String) && code.present? && code.bytesize <= MAXIMUM_CODE_BYTES
  end

  # 監査ログの対象名。code は残さない。
  def name
    admin_name
  end

  # 管理者による無効化は、枠の枯渇や期限切れより優先して示す。枯渇は回数を足せば解消するが、無効化は戻せない。
  def status(now = Time.current)
    return "revoked" if revoked_at?
    return "expired" if expires_at && expires_at <= now
    return "exhausted" if remaining_uses&.zero?

    "active"
  end

  # @param registration_method [String, nil] 登録に使う認証方式（email・x_twitter）。まだ決まっていなければ nil
  # @raise [Unavailable] 新しい登録を受け付けられない
  def ensure_available!(registration_method:, now: Time.current)
    current = status(now)
    raise Unavailable.new(current.to_sym) unless current == "active"
    raise Unavailable.new(:method_not_allowed) unless registration_method.nil? || accepts?(registration_method)
  end

  def accepts?(method)
    [ "any", method ].include?(registration_method)
  end

  # テナントを1つ作ったことを数える。行をロックしたまま、テナントの作成と同じトランザクションで呼ぶこと。
  def consume!
    update!(remaining_uses: remaining_uses && remaining_uses - 1, used_count: used_count + 1)
  end

  # 残り回数を置き換える（nil は無制限）。累計は変えない。
  #
  # expected_lock_version は管理者が見ていた版。その後に登録や別の変更があれば、見ていない消費を打ち消さないよう断る。
  #
  # @raise [ActiveRecord::StaleObjectError] 管理者が見た後に変わっている
  # @raise [Revoked] 無効化されている
  def change_remaining_uses!(value, expected_lock_version:)
    with_lock do
      raise Revoked if revoked_at?
      raise ActiveRecord::StaleObjectError.new(self, "update") unless lock_version == expected_lock_version

      update!(remaining_uses: value)
    end
  end

  # 今後の受付を止める。元に戻せない。作成済みのテナントには触れない。
  def revoke!(now = Time.current)
    with_lock do
      raise Revoked if revoked_at?

      update!(revoked_at: now)
    end
  end

  private

  def assign_code
    self.code ||= OrganizationInvite.generate_code
  end
end
