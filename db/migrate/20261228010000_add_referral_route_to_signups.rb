class AddReferralRouteToSignups < ActiveRecord::Migration[8.1]
  # LP でコピーされた紹介リンクの経路。ブラウザから届く未検証の値なので、認証や認可には使わない。NULL は紹介を経ていない登録。
  # 認可画面へ移動する間は discord_authentication_requests に預かり、登録が確定した分だけを organization_reservations に残す。
  def change
    %i[discord_authentication_requests organization_reservations].each do |table|
      add_column table, :referral_route, :jsonb
      add_check_constraint table, "referral_route IS NULL OR organization_signup_link_id IS NOT NULL", name: "#{table}_referral_requires_signup_link"
    end
  end
end
