require "test_helper"

class ReferralRouteTest < ActiveSupport::TestCase
  test "LP が作る形式の経路だけを受け付ける" do
    assert ReferralRoute.valid?([ element(1) ])
    assert ReferralRoute.valid?(Array.new(20) { |index| element(index) })
    [ nil, "", {}, [], element(1), [ nil ], [ "lp_copy" ], [ [ element(1) ] ], [ element(1), element(1, "ts" => 5) ], Array.new(21) { |index| element(index) } ].each do |value|
      assert_not ReferralRoute.valid?(value), value.inspect
    end
  end

  test "要素の項目の過不足と、範囲外の値を断る" do
    [ { "id" => "short" }, { "id" => "#{"a" * 16}\n" }, { "id" => "=" * 16 }, { "id" => 1 }, { "id" => nil }, { "source" => "other" }, { "source" => nil },
      { "ts" => 0 }, { "ts" => -1 }, { "ts" => 1.5 }, { "ts" => "1798416000" }, { "ts" => 253_402_300_800 }, { "ts" => nil }, { "user_agent" => "x" } ].each do |change|
      assert_not ReferralRoute.valid?([ element(1, change) ]), change.inspect
    end
    assert_not ReferralRoute.valid?([ element(1).except("ts") ])
  end

  test "招待リンクの無い記録には、経路を残せない" do
    assert_raises(ActiveRecord::CheckViolation) do
      DiscordAuthenticationRequest.transaction(requires_new: true) do
        DiscordAuthenticationRequest.issue!(state: "state", code_verifier: "verifier", referral_route: [ element(1) ])
      end
    end
  end

  private

  def element(number, change = {})
    { "id" => format("%016d", number), "source" => "lp_copy", "ts" => 1_798_416_000 }.merge(change)
  end
end
