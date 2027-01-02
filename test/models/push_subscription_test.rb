require "test_helper"

class PushSubscriptionTest < ActiveSupport::TestCase
  ENDPOINT = "https://fcm.googleapis.com/fcm/send/device"

  test "ブラウザの配信元ではない送信先と、暗号化できない鍵は登録できない" do
    %w[http://fcm.googleapis.com/a https://fcm.googleapis.com:8443/a https://user@fcm.googleapis.com/a https://fcm.googleapis.com.example.com/a
      https://localhost/a https://169.254.169.254/latest https://example.com/?fcm.googleapis.com].push("", "not a url").each do |endpoint|
      assert_includes register(users(:one), endpoint: endpoint).errors.attribute_names, :endpoint, endpoint
    end
    assert_includes register(users(:one), p256dh: "AAAA").errors.attribute_names, :p256dh
    assert_includes register(users(:one), auth: "AAAA").errors.attribute_names, :auth
    assert_equal 0, PushSubscription.count

    %w[https://fcm.googleapis.com/fcm/send/a https://updates.push.services.mozilla.com/wpush/v2/a https://web.push.apple.com/a https://wns2-by3p.notify.windows.com/w/?token=a].each do |endpoint|
      assert_empty register(users(:one), endpoint: endpoint).errors.to_a, endpoint
    end
  end

  test "同じ端末は1件にまとめ、別の利用者が登録すると持ち主が替わる" do
    register(users(:one))
    register(users(:one))
    assert_equal [ users(:one).id ], PushSubscription.pluck(:user_id)

    register(users(:two))
    assert_equal [ users(:two).id ], PushSubscription.pluck(:user_id)
  end

  test "1人の登録が上限を超えると、古いものから消す" do
    (PushSubscription::MAX_PER_USER + 1).times do |index|
      travel_to(index.minutes.from_now) { register(users(:one), endpoint: "#{ENDPOINT}#{index}") }
    end

    assert_equal PushSubscription::MAX_PER_USER, PushSubscription.count
    assert_not PushSubscription.exists?(endpoint: "#{ENDPOINT}0")
  end

  private

  def register(user, **attributes)
    PushSubscription.register(user, **push_subscription_attributes(endpoint: ENDPOINT), **attributes)
  end
end
