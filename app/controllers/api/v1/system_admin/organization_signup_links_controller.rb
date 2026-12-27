# 公開して配布するセルフサービス型招待リンクの発行・残り回数の変更・無効化と、リンクから作られたテナントの一覧。
#
# 変更と監査ログは同じトランザクションで確定し、記録できなければ変更も取り消す。
class Api::V1::SystemAdmin::OrganizationSignupLinksController < Api::V1::SystemAdmin::BaseController
  class AuditFailed < StandardError; end

  before_action :prevent_caching
  before_action :set_link, only: %i[show update revoke organizations]

  rescue_from ActiveRecord::RecordInvalid, with: ->(error) { render_validation(error.record.errors.map(&:message).uniq) }
  rescue_from ActiveRecord::StaleObjectError, with: -> {
    render_api_error(:stale_signup_link, "表示した後に、登録か別の変更がありました。最新の残り回数を確認してください", status: :conflict)
  }
  rescue_from OrganizationSignupLink::Revoked, with: -> {
    render_api_error(:signup_link_revoked, "この招待リンクは無効化されています", status: :conflict)
  }
  rescue_from AuditFailed, with: -> {
    render_api_error(:audit_failed, "監査ログを記録できなかったため、変更を取り消しました", status: :internal_server_error)
  }

  def index
    scope = OrganizationSignupLink.includes(:ai_usage_policy, :created_by_user).with_status(params[:status]).order(id: :desc)
    render_collection(scope, method(:link_json))
  end

  def show
    render json: { data: link_json(@link) }
  end

  def create
    input = request.request_parameters
    policy = AiUsagePolicy.find_by(id: input["ai_usage_policy_id"]) if input["ai_usage_policy_id"].is_a?(Integer)
    return render_validation([ "AI利用ポリシーを選択してください" ]) unless policy
    return render_validation([ "許可するファイル形式を指定してください" ]) unless [ true, false, nil ].include?(input["audio_only_uploads"])
    registration_method = input.fetch("registration_method", "any")
    return render_validation([ "登録方法を選択してください" ]) unless OrganizationSignupLink::REGISTRATION_METHODS.include?(registration_method)
    return unless valid_remaining_uses?(input, minimum: 1)

    expires_at = link_expiry(input["expires_at"])
    return if performed?

    link = OrganizationSignupLink.new(admin_name: input["admin_name"].to_s, ai_usage_policy: policy, audio_only_uploads: input["audio_only_uploads"] == true,
      registration_method: registration_method, remaining_uses: input["remaining_uses"], expires_at: expires_at, created_by_user: current_user)
    OrganizationSignupLink.transaction do
      link.save!
      audit!("organization.signup_link_created", link, changes: link.slice(:admin_name, :ai_usage_policy_id, :audio_only_uploads, :registration_method, :remaining_uses, :expires_at)
        .transform_values { |value| [ nil, value ] })
    end
    render json: { data: link_json(link) }, status: :created
  end

  # 発行後に変えられるのは残り回数だけ。
  def update
    input = request.request_parameters
    return unless valid_remaining_uses?(input, minimum: 0)
    return render_validation([ "表示した時点の版を指定してください" ]) unless input["lock_version"].is_a?(Integer)

    OrganizationSignupLink.transaction do
      @link.change_remaining_uses!(input["remaining_uses"], expected_lock_version: input["lock_version"])
      change = @link.saved_change_to_remaining_uses
      audit!("organization.signup_link_remaining_uses_changed", @link, changes: { remaining_uses: change }, metadata: { used_count: @link.used_count }) if change
    end
    render json: { data: link_json(@link) }
  end

  def revoke
    OrganizationSignupLink.transaction do
      @link.revoke!
      audit!("organization.signup_link_revoked", @link, changes: { revoked_at: [ nil, @link.revoked_at ] },
        metadata: { remaining_uses: @link.remaining_uses, used_count: @link.used_count })
    end
    render json: { data: link_json(@link) }
  end

  def organizations
    scope = @link.organization_reservations.where.not(completed_at: nil).includes(:organization, registrant_user: :discord_account).order(id: :desc)
    render_collection(scope) do |reservations|
      propagation = OrganizationSignupLinks::ReferralPropagation.new(@link, reservations.filter_map(&:referral_route))
      ->(reservation) { created_organization_json(reservation, propagation) }
    end
  end

  private

  def prevent_caching
    response.headers["Cache-Control"] = "private, no-store"
  end

  def set_link
    @link = OrganizationSignupLink.find_by(id: params[:id])
    render_not_found unless @link
  end

  # null は無制限を表すので、入力漏れを無制限として受け取らないよう、キーがあることも確かめる。
  def valid_remaining_uses?(input, minimum:)
    value = input["remaining_uses"]
    return true if input.key?("remaining_uses") && (value.nil? || (value.is_a?(Integer) && value.between?(minimum, OrganizationSignupLink::MAXIMUM_USES)))

    render_validation([ "残り利用可能回数は#{minimum}以上の整数か、無制限（null）で指定してください" ])
    false
  end

  # 長く掲載するリンクなので、個別の招待コードの最長期間は当てはめない。指定が無ければ期限なし。
  def link_expiry(value)
    return if value.blank?

    time = Time.iso8601(value.to_s)
    return time if time.future?

    render_validation([ "有効期限は今より後の日時を指定してください" ])
  rescue ArgumentError
    render_validation([ "有効期限が正しくありません" ])
  end

  def render_validation(messages)
    render_api_error(:invalid_signup_link, messages.first, status: :unprocessable_content, details: { errors: messages })
  end

  # 招待コードは監査ログに残さない（コードだけでテナントを作れるため）。
  # 記録の失敗は nil で返るので、例外にして変更ごと取り消す。
  def audit!(operation_type, link, changes:, metadata: {})
    record_operation!(operation_type: operation_type, target: link, organization: nil, changes: changes, metadata: metadata) || raise(AuditFailed)
  end

  # referral_route は、紹介を経ていない登録では nil。
  def created_organization_json(reservation, propagation)
    {
      id: reservation.organization_id, name: reservation.organization.name, created_at: reservation.completed_at,
      registrant: registrant_json(reservation),
      referral_route: reservation.referral_route&.map { |element| referral_element_json(element, propagation) }
    }
  end

  def registrant_json(reservation)
    user = reservation.registrant_user
    { id: user.id, email: user.email, discord_username: user.discord_account&.username, display_name: user.safe_display_name }
  end

  # registrants は、このコピーのリンクを開いて登録した人。コピーした人ではない。
  def referral_element_json(element, propagation)
    id = element["id"]
    element.slice("id", "source", "ts").merge(registrants: propagation.registrations(id).map { |registration| registrant_json(registration) },
      registrant_count: propagation.registration_count(id), descendant_count: propagation.descendant_count(id))
  end

  def link_json(link)
    {
      id: link.id, code: link.code, admin_name: link.admin_name,
      ai_usage_policy: { id: link.ai_usage_policy_id, name: link.ai_usage_policy.name },
      audio_only_uploads: link.audio_only_uploads, registration_method: link.registration_method, status: link.status,
      remaining_uses: link.remaining_uses, used_count: link.used_count,
      expires_at: link.expires_at, revoked_at: link.revoked_at,
      created_by: { id: link.created_by_user_id, display_name: link.created_by_user.safe_display_name },
      created_at: link.created_at, lock_version: link.lock_version
    }
  end
end
