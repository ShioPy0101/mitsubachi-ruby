# 組織ごとの汎用タグ。分野に固有の意味（鉄道の路線など）は持たない。
#
# 削除は deleted_at を入れるだけにする。行を消すと、自動処理が同じ名前のタグを作り直してしまうため。
class Tag < ApplicationRecord
  NAME_LIMIT = 100

  belongs_to :organization
  has_many :drive_item_tags, dependent: :delete_all

  scope :active, -> { where(deleted_at: nil) }

  before_validation :normalize_name

  validates :name, presence: { message: "タグ名を入力してください" },
    length: { maximum: NAME_LIMIT, message: "タグ名は#{NAME_LIMIT}文字以内で入力してください" }
  validate :name_has_no_control_characters

  # 全角・半角、大文字・小文字、空白の数だけが違う名前を同じ名前とみなす。重複の判定と検索の両方で使う。
  def self.normalize(name)
    name.to_s.scrub("").unicode_normalize(:nfkc).downcase.squish
  end

  def self.name_matching(query)
    where("tags.normalized_name LIKE ?", "%#{sanitize_sql_like(normalize(query))}%")
  end

  private

  def normalize_name
    self.name = name.to_s.scrub("").squish
    self.normalized_name = self.class.normalize(name)
  end

  def name_has_no_control_characters
    errors.add(:name, "タグ名に制御文字は使用できません") if name.match?(/[\p{Cc}\p{Cf}]/)
  end
end
