# X（Twitter）のアカウントと利用者の対応。識別には変わらない x_twitter_user_id だけを使う。
# username と display_name は認証のたびに X の今の値へ更新する。
class XTwitterAccount < ApplicationRecord
  belongs_to :user, inverse_of: :x_twitter_account

  validates :x_twitter_user_id, presence: true, uniqueness: true
  validates :username, :display_name, presence: true
end
