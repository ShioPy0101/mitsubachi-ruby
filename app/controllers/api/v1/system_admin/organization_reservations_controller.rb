# テナント作成の予約と、その招待コード。正式なテナントの一覧（admin/organizations）とは分けて扱う。
class Api::V1::SystemAdmin::OrganizationReservationsController < Api::V1::SystemAdmin::BaseController
  STATUS_SCOPES = {
    "pending" => ->(scope) { scope.where(completed_at: nil, cancelled_at: nil) },
    "completed" => ->(scope) { scope.where.not(completed_at: nil) },
    "cancelled" => ->(scope) { scope.where.not(cancelled_at: nil) }
  }.freeze

  before_action :set_reservation, only: %i[show cancel reissue_invite]

  rescue_from ActiveRecord::RecordInvalid, with: ->(error) { render_validation(error.record.errors.map(&:message).uniq) }
  rescue_from OrganizationReservations::InviteIssuer::Unavailable, with: -> {
    render_api_error(:reservation_closed, "この予約は完了しているか、取り消されています", status: :conflict)
  }

  def index
    response.headers["Cache-Control"] = "private, no-store"
    scope = OrganizationReservation.includes(:ai_usage_policy, :organization, :organization_invites).order(id: :desc)
    filter = STATUS_SCOPES[params[:status]]
    render_collection(filter ? filter.call(scope) : scope, method(:reservation_json))
  end

  def show
    response.headers["Cache-Control"] = "private, no-store"
    render json: { data: reservation_json(@reservation) }
  end

  def create
    input = request.request_parameters
    expires_at = invite_expiry(input["expires_at"])
    return if performed?

    policy = AiUsagePolicy.find_by(id: input["ai_usage_policy_id"]) if input["ai_usage_policy_id"].is_a?(Integer)
    return render_validation([ "AI利用ポリシーを選択してください" ]) unless policy
    return render_validation([ "許可するファイル形式を指定してください" ]) unless [ true, false, nil ].include?(input["audio_only_uploads"])

    reservation = OrganizationReservation.new(admin_name: input["admin_name"].to_s, organization_name: input["organization_name"]&.to_s,
      ai_usage_policy: policy, audio_only_uploads: input["audio_only_uploads"] == true, created_by_user: current_user)
    OrganizationReservation.transaction do
      reservation.save!
      issue_invite!(reservation, input["email"], expires_at)
    end
    record!("organization.reservation_created", reservation,
      changes: { admin_name: [ nil, reservation.admin_name ], organization_name: [ nil, reservation.organization_name ], ai_usage_policy_id: [ nil, policy.id ] })
    render json: { data: reservation_json(reservation.reload) }, status: :created
  end

  def cancel
    cancelled = @reservation.with_lock do
      next false unless @reservation.pending?

      now = Time.current
      @reservation.organization_invites.where(used_at: nil, revoked_at: nil).order(:id).lock.each { |invite| invite.update!(revoked_at: now) }
      @reservation.update!(cancelled_at: now)
    end
    raise OrganizationReservations::InviteIssuer::Unavailable unless cancelled

    record!("organization.reservation_cancelled", @reservation, changes: { cancelled_at: [ nil, @reservation.cancelled_at ] })
    render json: { data: reservation_json(@reservation.reload) }
  end

  def reissue_invite
    input = request.request_parameters
    expires_at = invite_expiry(input["expires_at"])
    return if performed?

    issue_invite!(@reservation, input["email"], expires_at)
    record!("organization.reservation_invite_reissued", @reservation)
    render json: { data: reservation_json(@reservation.reload) }, status: :created
  end

  private

  def set_reservation
    @reservation = OrganizationReservation.find_by(id: params[:id])
    render_not_found unless @reservation
  end

  # 指定が無ければ既定の期間。過去と、招待コードに共通の最長期間より先は受け付けない。
  def invite_expiry(value)
    return if value.blank?

    time = Time.iso8601(value.to_s)
    return time if time.future? && time <= OrganizationInvite::MAX_TTL.from_now

    render_validation([ "有効期限は今から#{OrganizationInvite::MAX_TTL.in_days.to_i}日以内で指定してください" ])
  rescue ArgumentError
    render_validation([ "有効期限が正しくありません" ])
  end

  def issue_invite!(reservation, email, expires_at)
    OrganizationReservations::InviteIssuer.call(reservation: reservation, actor: current_user, email: email.to_s, expires_at: expires_at)
  end

  def render_validation(messages)
    render_api_error(:invalid_reservation, messages.first, status: :unprocessable_content, details: { errors: messages })
  end

  # 招待コードは監査ログに残さない（コードだけでテナントを作れるため）。
  def record!(operation_type, reservation, changes: {})
    record_operation!(operation_type: operation_type, target: reservation, organization: reservation.organization, changes: changes)
  end

  def reservation_json(reservation)
    invite = reservation.organization_invites.max_by(&:id)
    {
      id: reservation.id, admin_name: reservation.admin_name, organization_name: reservation.organization_name,
      ai_usage_policy: { id: reservation.ai_usage_policy_id, name: reservation.ai_usage_policy.name },
      audio_only_uploads: reservation.audio_only_uploads, status: reservation.status,
      organization: reservation.organization&.slice(:id, :name),
      invite: invite && { code: invite.code, email: invite.email, expires_at: invite.expires_at, used_at: invite.used_at, status: invite.status },
      created_at: reservation.created_at, completed_at: reservation.completed_at, cancelled_at: reservation.cancelled_at
    }
  end
end
