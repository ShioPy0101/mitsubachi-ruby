# 自分の端末（ブラウザ）で通知を受け取る登録。組織ごとではなく利用者ごとに持ち、送る時点で組織の権限を確かめる。
class Api::V1::PushSubscriptionsController < ApplicationController
  before_action :authenticate_user!

  # public_key が null なら、このサーバーでは通知を使えない。
  def show
    render json: { data: { public_key: PushNotifications::Vapid.public_key } }
  end

  # 同じ端末の登録は上書きする。画面は、有効かを確かめるために何度でも呼んでよい。
  def create
    unless PushNotifications::Vapid.configured?
      return render_api_error(:conflict, "このサーバーでは通知を利用できません", status: :conflict)
    end

    subscription = PushSubscription.register(current_user, endpoint: params[:endpoint], p256dh: params[:p256dh], auth: params[:auth])
    return render_validation_failed(subscription) if subscription.errors.any?

    head :no_content
  end

  # 登録の有無によらず同じ応答を返す。
  def destroy
    current_user.push_subscriptions.where(endpoint: params[:endpoint].to_s).delete_all
    head :no_content
  end
end
