# ファイルへのタグの付与。ファイルとタグの組ごとに1行だけ持つ。
#
# removed_at の入った行は、利用者がそのタグを外した記録。画面・検索・件数には出さず、自動処理が
# 同じタグを付け直さないためだけに残す。利用者が付け直せば、同じ行を手動の付与に戻す。
class DriveItemTag < ApplicationRecord
  enum :source, { manual: "manual", automatic: "automatic" }, validate: true

  belongs_to :organization
  belongs_to :drive_item
  belongs_to :tag
  belongs_to :created_by_user, class_name: "User", optional: true

  scope :visible, -> { where(removed_at: nil) }
end
