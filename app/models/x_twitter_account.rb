# X（Twitter）のアカウントと利用者の対応。識別には変わらない x_twitter_user_id だけを使う。
# username と display_name は認証のたびに X の今の値へ更新する。
class XTwitterAccount < ApplicationRecord
  belongs_to :user, inverse_of: :x_twitter_account

  # 重複は DB の一意制約だけで防ぐ。検証でも調べると、同時の登録で起きる例外が2種類になり、扱いを誤りやすい。
  validates :x_twitter_user_id, :username, :display_name, presence: true
end
