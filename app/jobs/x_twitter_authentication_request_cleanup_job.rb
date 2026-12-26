# 期限を過ぎた X の認証の途中の状態を消す。期限切れは使用済みかどうかに関わらず受け付けないので、消しても一度きりの保証は変わらない。
class XTwitterAuthenticationRequestCleanupJob < ApplicationJob
  queue_as :maintenance

  def perform
    XTwitterAuthenticationRequest.expired.in_batches(of: 1_000, &:delete_all)
  end
end
