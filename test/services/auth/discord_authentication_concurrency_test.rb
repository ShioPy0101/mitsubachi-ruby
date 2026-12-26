require "test_helper"
require "test_helpers/lock_race_helper"

class DiscordAuthenticationConcurrencyTest < ActiveSupport::TestCase
  include LockRaceHelper

  self.use_transactional_tests = false

  FakeClient = Struct.new(:profile) do
    def authorization_url(state:, **) = state
    def fetch_profile(**) = profile
  end

  setup do
    @frontend_url = ENV["FRONTEND_URL"]
    ENV["FRONTEND_URL"] = "https://front.example"
    @id = SecureRandom.random_number(10**15).to_s
    @links = Array.new(2) do
      OrganizationSignupLink.create!(admin_name: "race-#{@id}", ai_usage_policy: ai_usage_policies(:browser), remaining_uses: 1, created_by_user: users(:two))
    end
  end

  teardown do
    ENV["FRONTEND_URL"] = @frontend_url
    reservations = OrganizationReservation.where(organization_signup_link: @links)
    organization_ids = reservations.pluck(:organization_id)
    reservations.delete_all
    OrganizationMembership.where(organization_id: organization_ids).delete_all
    accounts = DiscordAccount.where(discord_user_id: @id)
    user_ids = accounts.pluck(:user_id)
    accounts.delete_all
    User.where(id: user_ids).delete_all
    Organization.where(id: organization_ids).delete_all
    DiscordAuthenticationRequest.where(organization_signup_link: @links).delete_all
    @links.each(&:delete)
  end

  test "同じ Discord アカウントの登録が重なっても、テナントは1つだけ作り、もう一方はログインにする" do
    first, second = race_behind(-> { OrganizationSignupLink.lock.find(@links.first.id) }, authenticate(@links.first), authenticate(@links.first))
    assert_equal first.user, second.user
    assert first.reservation
    assert_nil second.reservation
    assert_equal [ 0, 1 ], [ @links.first.reload.remaining_uses, @links.first.used_count ]
  end

  test "同じ認証を同時に確定しても、Discord と通信するのは1件だけ" do
    task = authenticate(@links.first)
    request = DiscordAuthenticationRequest.find_by!(organization_signup_link: @links.first)
    won, lost = race_behind(-> { request.lock! }, task, task)
    assert won.reservation
    assert_equal :discord_authorization_failed, lost.code
    assert_equal [ 0, 1 ], [ @links.first.reload.remaining_uses, @links.first.used_count ]
  end

  test "別々のリンクから同時に登録しても、1つのリンクだけを消費する" do
    results = race_behind(-> { OrganizationSignupLink.where(id: @links.map(&:id)).order(:id).lock.load }, *@links.map { |link| authenticate(link) })
    results.each { |result| assert_kind_of Auth::DiscordAuthentication::Result, result }
    assert_equal 1, results.map(&:user).uniq.size
    assert_equal 1, results.filter_map(&:reservation).size
    assert_equal [ 0, 1 ], @links.map { |link| link.reload.used_count }.sort
  end

  test "同じ Discord アカウントを2人が同時に連携しても、1人だけに結び付く" do
    profile = Discord::Client::Profile.new(id: @id, username: "race", display_name: "競合")
    pair = [ users(:one), users(:two) ]
    # 1人目が行を追加してから確定するまで待たせ、2人目が「まだ使われていない」と判断した後に重複させる。
    results = race_behind(-> { DiscordAccount.create!(user: users(:one), discord_user_id: @id, username: "a", display_name: "a") },
      -> { Auth::DiscordAccountLinking.link!(User.find(users(:two).id), profile) })
    assert_equal [ :discord_account_taken ], results.map(&:code)
    assert_equal [ users(:one).id ], DiscordAccount.where(user: pair).pluck(:user_id)
  ensure
    DiscordAccount.where(user: pair).delete_all
  end

  test "連携の解除とメールアドレスの削除が重なっても、ログインの手段が1つは残る" do
    user = User.create!(email: "race-#{@id}@example.com", password: SecureRandom.hex(16))
    DiscordAccount.create!(user: user, discord_user_id: @id, username: "race", display_name: "競合")
    clear_email = lambda do
      target = User.find(user.id)
      target.with_lock { target.update(email: "") }
    end
    cleared, unlinked = race_behind(-> { User.lock.find(user.id) }, clear_email, -> { Auth::DiscordAccountLinking.unlink!(User.find(user.id)) })
    assert_equal [ true, :last_login_method ], [ cleared, unlinked.code ]
    assert DiscordAccount.exists?(user: user)
  ensure
    DiscordAccount.where(user: user).delete_all
    user&.delete
  end

  private

  def authenticate(link)
    service = Auth::DiscordAuthentication.new(client: FakeClient.new(Discord::Client::Profile.new(id: @id, username: "race", display_name: "競合#{@id}")))
    state, request_token = service.start(invite_code: link.code)
    -> { service.complete(request_token: request_token, state: state, code: "code") }
  end
end
