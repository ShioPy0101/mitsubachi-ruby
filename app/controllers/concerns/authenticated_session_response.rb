# 認証を終えた利用者のセッションを作り、監査ログと応答をそろえる。認証方式ごとの controller で共通。
module AuthenticatedSessionResponse
  private

  # @param reservation [OrganizationReservation, nil] この認証で作ったテナントの記録
  # @param organization [Organization, nil] 監査ログに残す組織。省略すると、作ったテナントか最初の所属
  def render_authenticated_user(user, operation_type:, reservation: nil, organization: nil, metadata: {})
    create_authenticated_session!(user)
    record_tenant_created!(reservation, user, metadata) if reservation
    record_operation!(
      operation_type: operation_type,
      actor_user: user,
      organization: reservation&.organization || organization || login_organization_for(user),
      target: user,
      metadata: metadata
    )

    render json: {
      message: "ログインに成功しました",
      user: {
        id: user.id,
        email: user.email,
        display_name: user.display_name
      },
      # 複数の組織に所属する利用者でも、作成した組織を選んだ状態で始められるようにする。
      created_organization: reservation&.organization&.slice(:id, :name)
    }, status: :ok
  end

  def record_tenant_created!(reservation, user, metadata)
    organization = reservation.organization
    record_operation!(operation_type: "organization.created", actor_user: user, organization: organization, target: organization,
      changes: { name: [ nil, organization.name ] },
      metadata: metadata.merge({ organization_reservation_id: reservation.id, organization_signup_link_id: reservation.organization_signup_link_id }.compact))
  end

  def login_organization_for(user)
    user.organization_memberships.active.includes(:organization).order(:organization_id).first&.organization
  end
end
