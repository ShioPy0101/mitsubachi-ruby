class Api::V1::MeController < ApplicationController
  EMAIL_CHANGE_REQUEST_IP_LIMIT = 20
  EMAIL_CHANGE_REQUEST_EMAIL_LIMIT = 5
  EMAIL_CHANGE_REQUEST_PERIOD = 15.minutes

  before_action :authenticate_user!, except: %i[approve_email_change verify_email_change]
  before_action :rate_limit_email_change_request!, only: :request_email_change

  def show
    render json: me_response_json(current_user)
  end

  def update
    before_display_name = current_user.display_name
    current_user.assign_attributes(update_params)

    if current_user.display_name.blank?
      current_user.errors.add(:display_name, "を入力してください")
      return render_validation_failed(current_user)
    end

    if current_user.save
      record_operation!(
        operation_type: "user.profile_updated",
        target: current_user,
        changes: { display_name: [ before_display_name, current_user.display_name ] }
      ) if before_display_name != current_user.display_name

      render json: { data: user_json(current_user) }
    else
      render_validation_failed(current_user)
    end
  end

  def request_email_change
    result = UserEmailChanges::RequestService.new(
      user: current_user,
      email: email_change_params.fetch(:email),
      reauthentication_id: session[:email_change_authentication_id]
    ).call
    record_operation!(
      operation_type: "user.email_change_requested",
      target: current_user,
      metadata: { email_identifier: result.email_change.new_email_digest }
    )

    render json: {
      message: "現在のメールアドレスに変更承認メールを送信しました",
      pending_email: nil,
      email_change_stage: "awaiting_old_email_approval"
    }, status: :ok
  rescue UserEmailChanges::ConfirmService::Failure => error
    render_api_error(error.code, error.message, status: error.status,
                     details: error.code == :reauthentication_required ? { login_path: "/login", intent: "email_change" } : {})
  rescue ActionController::ParameterMissing => error
    render_api_error(:bad_request, "#{error.param} は必須です", status: :bad_request)
  rescue ActiveRecord::RecordInvalid => error
    record_email_change_failure!(error.record.errors.full_messages.first)
    render_validation_failed(error.record)
  rescue ActiveRecord::RecordNotUnique
    record_email_change_failure!("このメールアドレスは既に使用されています")
    render_validation_failed([ "このメールアドレスは既に使用されています" ])
  rescue StandardError => error
    record_email_change_failure!("確認メールの送信に失敗しました")
    record_mail_delivery_failure!(error, phase: "email_change_request")
    Rails.logger.error("[me.email_change] delivery failed user_id=#{current_user.id} error=#{error.class}")
    render_api_error(:email_delivery_failed, "確認メールの送信に失敗しました", status: :unprocessable_content)
  end

  def approve_email_change
    result = UserEmailChanges::ConfirmService.new(token: params[:token]).approve
    record_operation!(operation_type: "user.email_change_approved", actor_user: result.user, target: result.user)
    render json: { message: "新しいメールアドレスに確認メールを送信しました", email_change_stage: "awaiting_new_email_confirmation" }
  rescue UserEmailChanges::ConfirmService::Failure => error
    render_api_error(error.code, error.message, status: error.status)
  rescue StandardError => error
    record_mail_delivery_failure!(error, phase: "email_change_approval")
    render_api_error(:email_delivery_failed, "確認メールの送信に失敗しました", status: :unprocessable_content)
  end

  def verify_email_change
    result = UserEmailChanges::ConfirmService.new(token: params[:token]).call
    record_operation!(
      operation_type: "user.email_changed",
      actor_user: result.user,
      organization: result.user.organization,
      target: result.user,
      metadata: { email_identifier: result.user.email_digest }
    )

    render json: {
      message: "メールアドレスを変更しました",
      email: nil
    }, status: :ok
  rescue UserEmailChanges::ConfirmService::Failure => error
    record_email_change_failure!(error.message)
    render_api_error(:email_change_failed, error.message, status: error.status)
  rescue StandardError => error
    record_email_change_failure!("変更完了通知メールの送信に失敗しました")
    record_mail_delivery_failure!(error, phase: "email_change_confirmation")
    Rails.logger.error("[me.email_change] confirmation failed error=#{error.class}")
    render_api_error(:email_delivery_failed, "変更完了通知メールの送信に失敗しました", status: :unprocessable_content)
  end

  def cancel_email_change
    email_change = current_user.pending_email_change

    if email_change.present?
      current_user.with_lock do
        email_change.lock!
        email_change.update_columns(cancelled_at: Time.current, delivery_addresses_ciphertext: nil)
      end
      record_operation!(
        operation_type: "user.email_change_cancelled",
        target: current_user,
        metadata: { email_identifier: email_change.new_email_digest }
      )
    end

    render json: { message: "メールアドレス変更申請を取り消しました" }, status: :ok
  end

  private

  def update_params
    params.permit(:display_name)
  end

  def email_change_params
    params.permit(:email)
  end

  def user_json(user)
    pending_email_change = user.pending_email_change
    memberships = user.organization_memberships.active.includes(:organization).order(:organization_id)

    {
      id: user.id,
      organization_id: user.organization_id,
      organization_name: user.organization&.name,
      email: user.decrypted_email,
      pending_email: nil,
      email_change_stage: pending_email_change && (pending_email_change.old_email_approved_at ? "awaiting_new_email_confirmation" : "awaiting_old_email_approval"),
      name: user.name,
      display_name: user.display_name,
      role: user.role,
      system_admin: user.system_admin?,
      memberships: memberships.map { |membership| membership_json(membership) },
      suspended: user.suspended?,
      suspended_at: user.suspended_at,
      last_sign_in_at: user.last_sign_in_at,
      created_at: user.created_at,
      updated_at: user.updated_at
    }
  end

  def me_response_json(user)
    data = user_json(user)

    {
      data: data,
      user: data.slice(:id, :email, :display_name, :system_admin),
      memberships: data.fetch(:memberships)
    }
  end

  def membership_json(membership)
    {
      organization: {
        id: membership.organization.id,
        name: membership.organization.name
      },
      role: membership.role,
      status: membership.status,
      joined_at: membership.joined_at
    }
  end

  def rate_limit_email_change_request!
    checks = [
      rate_limit_result("email-change-ip", request.remote_ip, EMAIL_CHANGE_REQUEST_IP_LIMIT, EMAIL_CHANGE_REQUEST_PERIOD)
    ]
    normalized_email = normalize_email(params[:email])
    checks << rate_limit_result("email-change-email", normalized_email, EMAIL_CHANGE_REQUEST_EMAIL_LIMIT, EMAIL_CHANGE_REQUEST_PERIOD) if normalized_email.present?

    limited_result = checks.find { |result| !result.allowed? }
    return if limited_result.nil?

    response.headers["Retry-After"] = limited_result.retry_after.to_s
    render_api_error(
      :rate_limited,
      "リクエスト数が上限を超えました。しばらく待ってから再試行してください",
      status: :too_many_requests
    )
  end

  def rate_limit_result(namespace, key, limit, period)
    Security::RateLimiter.new(
      namespace: namespace,
      key: key,
      limit: limit,
      period: period
    ).call
  end

  def normalize_email(email)
    EmailIdentities::Digest.normalize(email)
  end

  def record_email_change_failure!(reason)
    actor = current_user_or_nil

    record_operation!(
      operation_type: "user.email_change_failed",
      actor_user: actor,
      organization: actor&.organization,
      target: actor,
      result: "failure",
      metadata: { reason: reason }
    )
  end

  def record_mail_delivery_failure!(error, phase:)
    actor = current_user_or_nil
    SystemEvents::Recorder.record!(
      event_type: "mail.delivery_failed",
      severity: "error",
      source: "mailer",
      organization: actor&.organization,
      related_user: actor,
      target: actor,
      request: request,
      error: error,
      metadata: { phase: phase }
    )
  end
end
