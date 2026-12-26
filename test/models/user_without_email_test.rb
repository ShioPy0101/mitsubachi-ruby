require "test_helper"

class UserWithoutEmailTest < ActiveSupport::TestCase
  test "X のアカウントを持つ利用者だけが、メールアドレス無しで何人でも登録できる" do
    users = Array.new(2) { |index| create_x_twitter_user(index) }
    assert_equal [ nil, nil ], users.map { |user| user.reload.email }
    user = User.new(password: SecureRandom.hex(16))
    assert_not user.valid?
    assert user.errors.of_kind?(:email, :blank)
    assert_not users(:one).update(email: "")
  end

  test "空文字は NULL として保存し、後からアドレスを登録できる" do
    user = create_x_twitter_user(1)
    assert user.update(email: " ")
    assert_nil user.reload.email
    assert user.update(email: " Later@Example.com ")
    assert_equal "later@example.com", user.reload.email
  end

  test "1つの X アカウントを2人に結び付けられない" do
    create_x_twitter_user(1)
    assert_raises(ActiveRecord::RecordNotUnique) { User.transaction(requires_new: true) { create_x_twitter_user(1) } }
  end

  test "初めてアドレスを登録したときは、変更前の宛先への通知を送らない" do
    ENV["FRONTEND_URL"], original = "https://front.example", ENV["FRONTEND_URL"]
    user = create_x_twitter_user(1)
    result = UserEmailChanges::RequestService.new(user: user, email: "first@example.com").call
    assert_no_difference -> { ActionMailer::Base.deliveries.size } do
      UserEmailChanges::ConfirmService.new(token: result.token).call
    end
    assert_equal "first@example.com", user.reload.email
  ensure
    ENV["FRONTEND_URL"] = original
  end

  test "宛先を指定した招待は断り、指定の無い招待は承諾できる" do
    user = create_x_twitter_user(1)
    addressed = OrganizationInvite.create!(organization: organizations(:one), code: "addressed", email: "someone@example.com", expires_at: 1.day.from_now)
    error = assert_raises(OrganizationInvitations::AcceptanceService::Failure) { OrganizationInvitations::AcceptanceService.call(token: addressed.code, user: user) }
    assert_equal :email_mismatch, error.code
    open = OrganizationInvite.create!(organization: organizations(:one), code: "open", expires_at: 1.day.from_now)
    assert OrganizationInvitations::AcceptanceService.call(token: open.code, user: user).membership.active?
  end

  private

  def create_x_twitter_user(number)
    user = User.new(password: SecureRandom.hex(16), display_name: "X#{number}")
    user.build_x_twitter_account(x_twitter_user_id: number.to_s, username: "user#{number}", display_name: "X#{number}")
    user.save!
    user
  end
end
