require "test_helper"
require "test_helpers/discord_authentication_helper"

class SignupReferralTest < ActionDispatch::IntegrationTest
  include DiscordAuthenticationHelper

  FIRST, SECOND = %w[a b].map.with_index { |letter, index| { "id" => letter * 16, "source" => "lp_copy", "ts" => 1_798_416_000 + index } }

  setup do
    @link = create_link
  end

  test "紹介リンクからの登録では、確定したときに経路を残す" do
    state = start!(invite_code: @link.code, referral_route: [ FIRST, SECOND ])
    assert_equal 0, OrganizationReservation.where.not(referral_route: nil).count
    callback!(state)
    assert_response :ok
    assert_equal [ FIRST, SECOND ], @link.organization_reservations.sole.referral_route
    assert_equal [ 4, 1 ], [ @link.reload.remaining_uses, @link.used_count ]
  end

  test "登録済みの利用者が紹介リンクから始めても、ログインになり、経路を残さず回数も使わない" do
    authenticate!(invite_code: @link.code)
    reset!
    assert_no_difference [ "User.count", "OrganizationReservation.count" ] do
      authenticate!(invite_code: @link.code, referral_route: [ FIRST ])
    end
    assert_response :ok
    assert_nil @link.organization_reservations.sole.referral_route
    assert_equal 1, @link.reload.used_count
  end

  test "紹介リンクでも、元の招待リンクの期限・回数・無効化・認証方式の制限をそのまま受ける" do
    { { remaining_uses: 0 } => "invitation_exhausted", { revoked_at: Time.current } => "invitation_revoked",
      { expires_at: 1.minute.ago } => "invitation_expired", { registration_method: "email" } => "invitation_method_not_allowed" }.each do |attributes, code|
      link = create_link(**attributes)
      post AUTH_PATH, params: { invite_code: link.code, referral_route: [ FIRST ] }, as: :json
      assert_failure :unauthorized, code

      link = create_link
      state = start!(invite_code: link.code, referral_route: [ FIRST ])
      link.update!(attributes)
      assert_no_difference([ "User.count", "OrganizationReservation.count" ]) { callback!(state) }
      assert_failure :unauthorized, code
    end
  end

  test "壊れた経路と、招待コードの無い経路を断る" do
    [ "x", [], [ "lp_copy" ], [ { "a" => 1 } ], FIRST, [ FIRST, FIRST ], [ FIRST.merge("ip" => "192.0.2.1") ],
      Array.new(21) { |index| FIRST.merge("id" => format("%016d", index)) } ].each do |route|
      assert_no_difference -> { DiscordAuthenticationRequest.count } do
        post AUTH_PATH, params: { invite_code: @link.code, referral_route: route }, as: :json
      end
      assert_failure :bad_request, "invalid_referral"
    end
    post AUTH_PATH, params: { referral_route: [ FIRST ] }, as: :json
    assert_failure :bad_request, "invalid_referral"
  end

  test "経路をリクエストのログに残さない" do
    filtered = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters).filter("referral_route" => [ FIRST ], "invite_code" => @link.code)
    assert_not_includes filtered.to_s, FIRST["id"]
    assert_not_includes filtered.to_s, @link.code
  end

  private

  def create_link(**attributes)
    OrganizationSignupLink.create!(admin_name: "公開", ai_usage_policy: ai_usage_policies(:gemini), created_by_user: users(:two), **{ remaining_uses: 5 }.merge(attributes))
  end
end
