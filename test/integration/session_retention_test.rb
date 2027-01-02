require "test_helper"

class SessionRetentionTest < ActionDispatch::IntegrationTest
  test "ログインは最後の利用から14日間保持し、使うたびに延びる" do
    sign_in_with_magic_link(users(:one))
    travel 13.days
    get "/api/v1/me"
    assert_response :ok
    travel 13.days
    get "/api/v1/me"
    assert_response :ok
    travel 15.days
    get "/api/v1/me"
    assert_response :unauthorized
  end
end
