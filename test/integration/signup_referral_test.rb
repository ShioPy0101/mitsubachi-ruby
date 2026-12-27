require "test_helper"
require "test_helpers/discord_authentication_helper"

class SignupReferralTest < ActionDispatch::IntegrationTest
  include DiscordAuthenticationHelper

  FIRST, SECOND, THIRD, BRANCH = %w[a b c d].map.with_index { |letter, index| { "id" => letter * 16, "source" => "lp_copy", "ts" => 1_798_416_000 + index } }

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

  test "管理画面では直接の登録と紹介を区別し、共通する識別子から伝わり方と分岐をたどれる" do
    register_as("1", "直接", nil)
    register_as("2", "紹介A", [ FIRST ])
    register_as("3", "紹介B", [ FIRST ])
    register_as("4", "孫", [ FIRST, SECOND, THIRD ])
    register_as("5", "分岐", [ FIRST, BRANCH ])
    # 別の招待リンクが同じ識別子を名乗っていても混ぜない。
    register_as("6", "別のリンク", [ SECOND ], link: create_link)

    rows = created_organizations
    assert_nil rows.fetch("直接")
    assert_equal [ FIRST, SECOND, THIRD ], rows.fetch("孫").map { |element| element.slice("id", "source", "ts") }
    assert_equal [ %w[紹介A 紹介B], [], %w[孫] ], rows.fetch("孫").map { |element| element["registrants"].pluck("display_name") }
    assert_equal [ [ 2, 4 ], [ 0, 1 ], [ 1, 1 ] ], rows.fetch("孫").map { |element| element.values_at("registrant_count", "descendant_count") }
    assert_equal [ [ 2, 4 ], [ 1, 1 ] ], rows.fetch("分岐").map { |element| element.values_at("registrant_count", "descendant_count") }
  end

  test "多数の人が登録したコピーでは一部だけを返し、人数で分かるようにする" do
    @link.update!(remaining_uses: nil)
    6.times { |index| register_as("1#{index}", "登録者#{index}", [ FIRST ]) }
    element = created_organizations.fetch("登録者5").sole
    assert_equal (0..4).map { |index| "登録者#{index}" }, element["registrants"].pluck("display_name")
    assert_equal [ 6, 6 ], element.values_at("registrant_count", "descendant_count")
  end

  private

  def create_link(**attributes)
    OrganizationSignupLink.create!(admin_name: "公開", ai_usage_policy: ai_usage_policies(:gemini), created_by_user: users(:two), **{ remaining_uses: 5 }.merge(attributes))
  end

  def register_as(id, name, route, link: @link)
    reset!
    Rails.cache.clear
    @profile = Discord::Client::Profile.new(id: id, username: "user#{id}", display_name: name)
    authenticate!(invite_code: link.code, referral_route: route)
    assert_response :ok
  end

  # @return [Hash{String => Array, nil}] 登録者の表示名から referral_route
  def created_organizations
    users(:two).update!(role: :system_admin)
    sign_in_with_magic_link(users(:two))
    get "/api/v1/system_admin/organization_signup_links/#{@link.id}/organizations"
    assert_response :ok
    response.parsed_body.fetch("data").to_h { |row| [ row.dig("registrant", "display_name"), row.fetch("referral_route") ] }
  end
end
