class Api::V1::Admin::UsersController < Api::V1::Admin::BaseController
  class AuditFailed < StandardError; end

  rescue_from AuditFailed, with: -> {
    render_api_error(:audit_failed, "監査ログを記録できなかったため、変更を取り消しました", status: :internal_server_error)
  }

  SORT_COLUMNS = {
    "created_at" => :created_at,
    "last_sign_in_at" => :last_sign_in_at,
    "email" => :email,
    "name" => :name
  }.freeze

  def index
    scope = scoped_users.includes(:organization, :discord_account)
    scope = apply_filters(scope)
    scope = scope.order(sort_column => sort_direction, id: :asc)

    render_collection(scope, method(:user_json))
  end

  def show
    user = find_scoped_user
    return render_not_found if user.nil?

    render json: { data: user_json(user) }
  end

  def update
    user = find_scoped_user
    return render_not_found if user.nil?

    attributes = params.require(:user).permit(:name, :email, :role).to_h
    if attributes.key?("role") && !%w[member system_admin].include?(attributes["role"])
      return render_error(:validation_error, "role が不正です", :unprocessable_content)
    end
    return render_error(:forbidden, "最後の system_admin は変更できません", :forbidden) if demotes_last_system_admin?(user, attributes)

    # 本人が Discord の連携を解除するのと同時にメールアドレスを空にすると、ログインの手段が無くなる。
    # 行をロックして読み直し、今の連携の状態で検証する。
    #
    # OperationLog.visible_to は、権限の記録が無い旧ログの公開可否を role の変更ログで判定する。変更だけが先に見えると
    # 降格した system_admin の旧ログが組織管理者に公開されるため、変更と監査ログを同じトランザクションで確定する。
    updated = user.with_lock do
      before = user.slice("name", "email", "role")
      next false unless user.update(attributes)

      # Recorder は保存に失敗すると nil を返す。例外にしないと、記録の無い変更が確定する。
      record_admin_operation!(
        operation_type: "user.updated",
        target: user,
        organization: user.organization,
        changes: changed_values(before, user.slice("name", "email", "role"))
      ) || raise(AuditFailed)
      true
    end
    return render_validation_error(user) unless updated

    render json: { data: user_json(user) }
  end

  def suspend
    user = find_scoped_user
    return render_not_found if user.nil?
    return render_error(:forbidden, "最後の system_admin は停止できません", :forbidden) if last_active_system_admin?(user)

    if user.update(suspended_at: Time.current)
      record_admin_operation!(operation_type: "user.suspended", target: user, organization: user.organization, changes: { suspended_at: [ nil, user.suspended_at ] })
      render json: { data: user_json(user) }
    else
      render_validation_error(user)
    end
  end

  def unsuspend
    user = find_scoped_user
    return render_not_found if user.nil?

    before = user.suspended_at
    if user.update(suspended_at: nil)
      record_admin_operation!(operation_type: "user.unsuspended", target: user, organization: user.organization, changes: { suspended_at: [ before, nil ] })
      render json: { data: user_json(user) }
    else
      render_validation_error(user)
    end
  end

  private

  def find_scoped_user
    scoped_users.includes(:organization).find_by(id: params[:id])
  end

  def apply_filters(scope)
    if params[:q].present?
      query = "%#{ActiveRecord::Base.sanitize_sql_like(params[:q].to_s)}%"
      # Discord で登録した利用者は名前とメールアドレスが無いので、表示名と Discord のユーザー名でも探せるようにする。
      scope = scope.where("users.name ILIKE :query OR users.email ILIKE :query OR users.display_name ILIKE :query", query: query)
                   .or(scope.where(id: DiscordAccount.where("username ILIKE ?", query).select(:user_id)))
    end

    case params[:role]
    when "system_admin"
      scope = scope.system_admin
    when "member"
      scope = scope.where.not(role: :system_admin)
    end
    if params[:organization_id].present? && !organization_path_scope?
      scope = scope.joins(:organization_memberships).merge(
        OrganizationMembership.active.where(organization_id: params[:organization_id])
      )
    end
    scope = apply_status_filter(scope)
    scope.distinct
  end

  def apply_status_filter(scope)
    case params[:status].to_s
    when "active"
      scope.active
    when "suspended"
      scope.suspended
    else
      scope
    end
  end

  def demotes_last_system_admin?(user, attributes)
    return false unless user.system_admin?
    return false if attributes["role"].blank? || attributes["role"] == "system_admin"

    last_active_system_admin?(user)
  end

  def last_active_system_admin?(user)
    user.system_admin? && !User.system_admin.active.where.not(id: user.id).exists?
  end

  def sort_column
    SORT_COLUMNS.fetch(params[:sort].to_s, :created_at)
  end

  def user_json(user)
    {
      id: user.id,
      organization_id: user.organization_id,
      organization_name: user.organization&.name,
      email: user.email,
      discord_username: user.discord_account&.username,
      name: user.name,
      display_name: user.display_name,
      role: user.system_admin? ? "system_admin" : "member",
      system_admin: user.system_admin?,
      suspended: user.suspended?,
      suspended_at: user.suspended_at,
      last_sign_in_at: user.last_sign_in_at,
      created_at: user.created_at,
      updated_at: user.updated_at
    }
  end

  def changed_values(before, after)
    before.each_with_object({}) do |(key, old_value), changes|
      new_value = after[key]
      changes[key] = [ old_value, new_value ] if old_value != new_value
    end
  end
end
