module Auth
  class MagicLinks
    REGISTRATION_STAND_BY_WINDOW = 15.minutes
    AUTHENTICATION_TOKEN_TTL = 15.minutes

    Failure = Class.new(StandardError) do
      attr_reader :message, :status, :code

      def initialize(message, status, code: :authentication_failed)
        @message = message
        @status = status
        @code = code
        super(message)
      end
    end

    VerificationResult = Data.define(:user, :organization_invite, :purpose)
    RequestResult = Data.define(:email, :token, :user, :organization, :organizations, :organization_invite, :authentication) do
      # 登録の案内に載せる参加先。テナントを作る招待では、まだ組織が無い。
      def destination_name
        organization_invite&.destination_name(user)
      end

      def creates_organization?
        !!organization_invite&.tenant_creation?
      end
    end

    def self.normalize_email(email)
      email.to_s.strip.downcase
    end

    def self.normalize_display_name(display_name)
      display_name.to_s.strip.presence
    end

    def request_registration(email:, invite_code:, display_name: nil)
      email = self.class.normalize_email(email)
      display_name = self.class.normalize_display_name(display_name)

      raise Failure.new("email は必須です", :bad_request) if email.blank?
      raise Failure.new("invite_code は必須です", :bad_request) if invite_code.blank?
      raise Failure.new("表示名は100文字以内で入力してください", :bad_request) if display_name&.length.to_i > 100

      build_registration_request!(email:, invite_code:, display_name:)
    end

    def request_login(email:)
      email = self.class.normalize_email(email)
      raise Failure.new("email は必須です", :bad_request) if email.blank?

      build_login_request!(email:)
    end

    def check_registration_invite!(code)
      invite = OrganizationInvite.find_by(code: code) if code.is_a?(String) && code.bytesize <= 128
      validate_invite_for_registration!(invite, Time.current)
    end

    def verify(raw_token, expected_purpose: nil)
      raise Failure.new("token は必須です", :bad_request) if raw_token.blank?

      verify_token!(raw_token, expected_purpose:)
    end

    private

    def build_registration_request!(email:, invite_code:, display_name:)
      raw_token = SecureRandom.urlsafe_base64(32)
      hashed_token = Digest::SHA256.hexdigest(raw_token)
      now = Time.current
      stand_by_user = nil
      invite = nil
      authentication = nil

      ActiveRecord::Base.transaction do
        invite = OrganizationInvite.find_by(code: invite_code)
        invite&.lock_for_use!
        validate_invite_for_registration!(invite, now)
        validate_invite_email!(invite, email)
        existing_user = find_user_by_email(email)
        existing_user&.lock!
        validate_user_for_registration!(existing_user, invite)
        validate_display_name_for_registration!(display_name, invite, existing_user)
        clear_stale_stand_by!(existing_user, now) if existing_user.present?

        stand_by_user = existing_user || User.new(email: email, organization: invite.organization)
        stand_by_user.display_name = display_name if display_name.present? && stand_by_user.display_name.blank?
        stand_by_user.password = SecureRandom.base64(32) unless stand_by_user.persisted?
        stand_by_user.save!
        expire_active_registration_authentications!(invite, now)
        invite.update!(stand_by_at: now, stand_by_user: stand_by_user)

        authentication = EmailAuthentication.create!(
          email: email,
          token: hashed_token,
          expires_at: now + AUTHENTICATION_TOKEN_TTL,
          purpose: "registration",
          delivery_token: raw_token,
          organization_invite: invite
        )
      end

      RequestResult.new(
        email:,
        token: raw_token,
        user: stand_by_user,
        organization: invite.organization,
        organizations: [ invite.organization ].compact,
        organization_invite: invite,
        authentication:
      )
    end

    def build_login_request!(email:)
      raw_token = SecureRandom.urlsafe_base64(32)
      hashed_token = Digest::SHA256.hexdigest(raw_token)
      now = Time.current
      user = nil
      authentication = nil

      ActiveRecord::Base.transaction do
        user = find_user_by_email(email)
        validate_user_for_login!(user, now:)
        user.lock!
        user.reload
        validate_user_for_login!(user, now:)
        expire_active_login_authentications!(email, now)

        authentication = EmailAuthentication.create!(
          email: email,
          token: hashed_token,
          expires_at: now + AUTHENTICATION_TOKEN_TTL,
          purpose: "login",
          delivery_token: raw_token
        )
      end

      organizations = login_organizations_for(user)
      RequestResult.new(
        email:,
        token: raw_token,
        user:,
        organization: organizations.first,
        organizations:,
        organization_invite: nil,
        authentication:
      )
    end

    def verify_token!(raw_token, expected_purpose:)
      hashed_token = Digest::SHA256.hexdigest(raw_token)
      now = Time.current
      verified_user = nil
      failure = nil
      authentication = nil

      ActiveRecord::Base.transaction do
        # Registration requests also take the invite lock before replacing its pending links.
        pending = EmailAuthentication.find_by(token: hashed_token)
        OrganizationInvite.find(pending.organization_invite_id).lock_for_use! if pending&.registration? && pending.organization_invite_id
        authentication = EmailAuthentication.lock.find_by(token: hashed_token)
        validate_authentication!(authentication, now)
        validate_authentication_purpose!(authentication, expected_purpose) if expected_purpose.present?

        user = find_user_by_email(authentication.email)
        validate_user_presence!(user)
        user.lock!
        user.reload

        if user.suspended?
          mark_authentication_used!(authentication, now)
          failure = Failure.new("このユーザーは停止されています", :unauthorized)
          next
        end

        invite = authentication.organization_invite
        if authentication.login?
          raise Failure.new("ログイン用リンクが正しくありません", :unauthorized) if invite.present?

          reject_pending_registration_verification!(user, now)
          reject_user_without_active_membership!(user)
          mark_authentication_used!(authentication, now)
          verified_user = user
          next
        end

        raise Failure.new("登録用リンクが正しくありません", :unauthorized) if invite.nil?

        invite.lock!
        invite.reload
        validate_invite_for_verification!(invite, user, now)
        if invite.tenant_creation?
          create_tenant_from_invite!(invite, user, now)
        else
          create_membership_from_invite!(invite, user, now)
        end
        invite.update!(used_at: now, used_by_user: user, stand_by_at: nil, stand_by_user: nil)
        mark_authentication_used!(authentication, now)
        verified_user = user
      end

      raise failure if failure

      VerificationResult.new(verified_user, authentication.organization_invite, authentication.purpose)
    end

    def validate_invite_for_registration!(invite, now)
      validate_invite_available!(invite, now)
      raise Failure.new("この招待コードでは登録手続きが進行中です", :conflict, code: :registration_in_progress) if invite_stand_by_active?(invite, now)
    end

    def validate_invite_available!(invite, now)
      raise Failure.new("招待コードが正しくありません", :unauthorized, code: :invalid_invitation) if invite.nil?
      raise Failure.new("この招待は取り消されています", :unauthorized, code: :invitation_revoked) if invite.revoked?
      raise Failure.new("この招待コードは既に使用されています", :unauthorized, code: :invitation_consumed) if invite.accepted?
      raise Failure.new("招待リンクの有効期限が切れています", :unauthorized, code: :invitation_expired) if invite.expires_at <= now
    end

    def validate_invite_email!(invite, email)
      return if invite.email.blank? || invite.email == email

      raise Failure.new("招待されたメールアドレスを入力してください", :unauthorized, code: :invitation_email_mismatch)
    end

    def validate_user_for_registration!(user, invite)
      return if user.nil?
      raise Failure.new("このユーザーは停止されています", :unauthorized) if user.suspended?
      raise Failure.new("このメールアドレスはすでにこのorganizationへ参加しています", :conflict) if !invite.tenant_creation? && user.organization_memberships.active.exists?(organization: invite.organization)
      raise Failure.new("このメールアドレスは現在検証中です", :conflict) if active_stand_by_invite_for(user).present?
    end

    def validate_user_for_login!(user, now:)
      validate_user_presence!(user)
      raise Failure.new("このユーザーは停止されています", :unauthorized, code: :user_suspended) if user.suspended?
      reject_pending_registration_verification!(user, now)
      reject_user_without_active_membership!(user)
    end

    def validate_display_name_for_registration!(display_name, invite, existing_user)
      # 新しいテナントには、名前が重なる利用者がまだいない。
      return if display_name.blank? || invite.tenant_creation?

      scope = invite.organization.users.where(display_name: display_name)
      scope = scope.where.not(id: existing_user.id) if existing_user.present?
      return unless scope.exists?

      raise Failure.new("この表示名は既に使用されています", :conflict)
    end

    def validate_user_presence!(user)
      raise Failure.new("ユーザーが存在しません", :unauthorized, code: :user_not_found) if user.nil?
    end

    def reject_pending_registration_verification!(user, now)
      return unless pending_registration_verification?(user, now)

      raise Failure.new("メール認証を完了してください", :unauthorized, code: :email_verification_required)
    end

    def reject_user_without_active_membership!(user)
      return if user.system_admin?
      return if user.organization_memberships.active.exists?

      raise Failure.new("所属する組織がありません", :forbidden, code: :organization_membership_required)
    end

    def validate_authentication!(authentication, now)
      raise Failure.new("リンクが正しくありません", :unauthorized) if authentication.nil?
      authentication.reload
      raise Failure.new("このリンクは既に使用されています", :unauthorized) if authentication.used_at.present?
      raise Failure.new("リンクの有効期限が切れています", :unauthorized) if authentication.expires_at <= now
    end

    def validate_authentication_purpose!(authentication, expected_purpose)
      return if authentication.purpose == expected_purpose

      raise Failure.new("リンクの用途が正しくありません", :unauthorized)
    end

    def validate_invite_for_verification!(invite, user, now)
      validate_invite_available!(invite, now)
      validate_invite_email!(invite, self.class.normalize_email(user.email))
      raise Failure.new("このユーザーは stand-by ではありません", :unauthorized) if invite.stand_by_user_id != user.id
      raise Failure.new("この invite_code は現在検証中ではありません", :unauthorized) unless invite_stand_by_active?(invite, now)
    end

    def mark_authentication_used!(authentication, now)
      authentication.update!(used_at: now)
    end

    def create_membership_from_invite!(invite, user, now)
      OrganizationMembership.create!(
        user: user,
        organization: invite.organization,
        role: :member,
        status: :active,
        joined_at: now
      )
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
      raise Failure.new("このメールアドレスはすでにこのorganizationへ参加しています", :conflict)
    end

    def create_tenant_from_invite!(invite, user, now)
      OrganizationReservations::Fulfillment.call(invite: invite, user: user, now: now)
    rescue OrganizationReservations::Fulfillment::Unavailable
      raise Failure.new("この招待コードでは組織を作成できません", :conflict, code: :reservation_closed)
    end

    def expire_active_login_authentications!(email, now)
      EmailAuthentication.where(purpose: "login", used_at: nil)
                         .where("expires_at > ?", now)
                         .where("LOWER(email) = ?", email.downcase)
                         .update_all(used_at: now, updated_at: now)
    end

    def expire_active_registration_authentications!(invite, now)
      invite.email_authentications
            .where(purpose: "registration", used_at: nil)
            .where("expires_at > ?", now)
            .update_all(used_at: now, updated_at: now)
    end

    def find_user_by_email(email)
      User.find_by("LOWER(email) = ?", self.class.normalize_email(email))
    end

    def invite_stand_by_active?(invite, now = Time.current)
      invite.stand_by_user.present? &&
        invite.stand_by_at.present? &&
        invite.stand_by_at > REGISTRATION_STAND_BY_WINDOW.ago(now)
    end

    def pending_registration_verification?(user, now)
      active_invites = OrganizationInvite.where(stand_by_user: user, used_at: nil)
                                         .where("stand_by_at > ?", REGISTRATION_STAND_BY_WINDOW.ago(now))
      return false unless active_invites.exists?

      EmailAuthentication.where(organization_invite: active_invites, purpose: "registration", used_at: nil)
                         .where("expires_at > ?", now)
                         .where("LOWER(email) = ?", user.email.downcase)
                         .exists?
    end

    def login_organizations_for(user)
      user.organization_memberships.active.includes(:organization).order(:organization_id).map(&:organization)
    end

    def active_stand_by_invite_for(user)
      OrganizationInvite.where(stand_by_user: user, used_at: nil)
                        .where("stand_by_at > ?", REGISTRATION_STAND_BY_WINDOW.ago)
                        .first
    end

    def clear_stale_stand_by!(user, now = Time.current)
      OrganizationInvite.where(stand_by_user: user, used_at: nil)
                        .where("stand_by_at IS NULL OR stand_by_at <= ?", REGISTRATION_STAND_BY_WINDOW.ago(now))
                        .update_all(stand_by_user_id: nil, stand_by_at: nil, updated_at: now)
    end
  end
end
