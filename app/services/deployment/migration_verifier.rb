module Deployment
  class MigrationVerifier
    def call
      pending_user_ids = pending_registration_user_ids
      users_requiring_membership = User.where.not(role: User.roles[:system_admin]).where.not(id: pending_user_ids).where.not(id: replaced_registration_user_ids)
      users_without_membership = users_requiring_membership.where.not(
        id: OrganizationMembership.active.select(:user_id)
      ).count
      duplicate_memberships = OrganizationMembership.group(:user_id, :organization_id).having("COUNT(*) > 1").count.length
      organization_mismatches = User.where.not(organization_id: nil).where.not(id: pending_user_ids).where.not(
        id: OrganizationMembership.select(:user_id).where("organization_memberships.organization_id = users.organization_id")
      ).count

      {
        valid: users_without_membership.zero? && duplicate_memberships.zero? && organization_mismatches.zero?,
        users: User.count,
        memberships: OrganizationMembership.count,
        pending_registration_users: User.where(id: pending_user_ids).count,
        users_without_membership:,
        duplicate_memberships:,
        organization_mismatches:
      }
    end

    private

    def pending_registration_user_ids
      OrganizationInvite
        .where(organization_invites: { used_at: nil })
        .where.not(organization_invites: { stand_by_user_id: nil })
        .select(:stand_by_user_id)
        .distinct
    end

    # 登録の途中でメールアドレスを入力し直すと、前のアドレスの仮の利用者が組織も所属も無いまま残る
    # （Auth::MagicLinks が組織を外す）。移行の漏れではないので、所属の無い利用者に数えない。
    def replaced_registration_user_ids
      User.registration_incomplete
          .where(organization_id: nil)
          .where("LOWER(users.email) IN (?)", EmailAuthentication.where(purpose: "registration").select("LOWER(email)"))
          .select(:id)
    end
  end
end
