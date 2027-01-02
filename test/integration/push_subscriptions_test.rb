require "test_helper"

class PushSubscriptionsTest < ActionDispatch::IntegrationTest
  PATH = "/api/v1/me/push_subscription"

  test "鍵を設定していないサーバーでは、公開鍵を返さず、登録も受け付けない" do
    sign_in_with_magic_link(users(:one))
    get PATH
    assert_equal({ "data" => { "public_key" => nil } }, response.parsed_body)
    post PATH, params: push_subscription_attributes, as: :json
    assert_response :conflict
  end

  test "ログインした利用者が、自分の端末を登録して取り消せる" do
    with_vapid do |keys|
      post PATH, params: push_subscription_attributes, as: :json
      assert_response :unauthorized

      sign_in_with_magic_link(users(:one))
      get PATH
      assert_equal keys[:public_key], response.parsed_body.dig("data", "public_key")

      2.times do
        post PATH, params: push_subscription_attributes, as: :json
        assert_response :no_content
      end
      assert_equal 1, users(:one).push_subscriptions.count

      post PATH, params: push_subscription_attributes(endpoint: "https://localhost/"), as: :json
      assert_response :unprocessable_content

      other = PushSubscription.register(users(:two), **push_subscription_attributes(endpoint: "https://web.push.apple.com/other"))
      delete PATH, params: { endpoint: other.endpoint }, as: :json
      assert_response :no_content
      assert PushSubscription.exists?(other.id), "他の利用者の端末は取り消せない"

      delete PATH, params: { endpoint: push_subscription_attributes[:endpoint] }, as: :json
      assert_response :no_content
      assert_equal 0, users(:one).push_subscriptions.count
    end
  end
end
