module Auth
  class MagicLinks
    REGISTRATION_STAND_BY_WINDOW = 15.minutes
    AUTHENTICATION_TOKEN_TTL = 15.minutes

    Failure = Auth::Failure

    # reservation は、この認証で作ったテナントの記録。テナントを作らない認証では nil。
    VerificationResult = Data.define(:user, :organization_invite, :purpose, :reservation)
    RequestResult = Data.define(:email, :token, :user, :organization, :organizations, :organization_invite, :authentication, :organization_signup_link) do
      def initialize(organization_signup_link: nil, **attributes)
        super(organization_signup_link: organization_signup_link, **attributes)
      end

      # 登録の案内に載せる参加先。テナントを作る招待では、まだ組織が無い。公開の招待リンクでは nil にする。
      # 組織名は申し込んだ人の表示名から決まるので、載せると任意の文章を他人のアドレスへ送れてしまう。
      def destination_name
        organization_invite&.destination_name(user)
      end

      def creates_organization?
        organization_signup_link.present? || !!organization_invite&.tenant_creation?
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

      link = OrganizationSignupLink.with_code(invite_code)
      return request_signup_link_registration(link:, email:, display_name:) if link

      build_registration_request!(email:, invite_code:, display_name:)
    end

    # @param code_binding [String, nil] 申し込んだブラウザのセッションに入れた値。渡すと、メールに確認コードも載せる
    def request_login(email:, code_binding: nil)
      email = self.class.normalize_email(email)
      raise Failure.new("email は必須です", :bad_request) if email.blank?

      build_login_request!(email:, code_binding:)
    end

    # メールの確認コードで、申し込んだブラウザ自身にログインする。iOS のホーム画面のアプリは Safari と Cookie を
    # 共有しないので、リンクを開いてもアプリにはログインできない。
    def verify_login_code(email:, code:, binding:)
      code = code.to_s.gsub(/[[:space:]-]/, "").unicode_normalize(:nfkc)
      authentication = use_login_code!(self.class.normalize_email(email), code, binding.to_s)

      verify_authentication!(authentication, expected_purpose: "login")
    end

    def check_registration_invite!(code)
      link = OrganizationSignupLink.with_code(code)
      return SignupLinkFailures.ensure_available!(link) if link

      invite = OrganizationInvite.find_by(code: code) if code.is_a?(String) && code.bytesize <= 128
      validate_invite_available!(invite, Time.current)
    end

    def verify(raw_token, expected_purpose: nil)
      raise Failure.new("token は必須です", :bad_request) if raw_token.blank?

      verify_token!(raw_token, expected_purpose:)
    end

    private

    # 登録済みの利用者には、テナントを作らずログイン用のリンクを送る。公開のリンクからアカウントの有無を調べられないよう、
    # 送れない場合（停止中など）も含めて失敗にしない。送るものが無ければ nil を返す。
    def request_signup_link_registration(link:, email:, display_name:)
      SignupLinkRegistration.new.request(link:, email:, display_name:) || begin
        request_login(email:)
      rescue Failure
        nil
      end
    end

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
        # stand-by は「最後に申し込んだ人」を表すだけで、招待コードを占有しない。メールアドレスを誤入力した人が
        # 待たずに入力し直せるよう、確認待ちの間の再申し込みは前の申し込みを置き換える。招待コードを消費するのは
        # verify_token! だけで、同時の申し込みと確認は lock_for_use! で直列になる。
        validate_invite_available!(invite, now)
        validate_invite_email!(invite, email)
        existing_user = find_user_by_email(email)
        lock_registration_users!(invite, existing_user)
        validate_user_for_registration!(existing_user, invite, now)
        release_replaced_stand_by_user!(invite, existing_user)
        validate_display_name_for_registration!(display_name, invite, existing_user)
        clear_unusable_stand_by!(existing_user, invite, now) if existing_user.present?

        stand_by_user = existing_user || User.new(email: email)
        # 登録を終えていない利用者は、入力し直した内容で始める。release_replaced_stand_by_user! で外れた組織もここで戻す。
        incomplete = existing_user.nil? || registration_incomplete?(existing_user)
        stand_by_user.organization ||= invite.organization if incomplete
        stand_by_user.display_name = display_name if display_name.present? && (incomplete || stand_by_user.display_name.blank?)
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

    def build_login_request!(email:, code_binding:)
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
          delivery_token: raw_token,
          code_digest: code_binding && EmailAuthentication.code_digest(EmailAuthentication.login_code_for(raw_token), code_binding)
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

    # 間違えた回数は、失敗として例外を返す前に確定させる。例外で transaction ごと戻ると、何度でも試せてしまう。
    def use_login_code!(email, code, binding)
      matched = nil
      EmailAuthentication.transaction do
        authentication = EmailAuthentication.lock
          .where(purpose: "login", used_at: nil).where.not(code_digest: nil)
          .where("LOWER(email) = ? AND expires_at > ?", email, Time.current).order(id: :desc).first
        next if authentication.nil? || authentication.code_attempts >= EmailAuthentication::LOGIN_CODE_MAX_ATTEMPTS

        if ActiveSupport::SecurityUtils.secure_compare(authentication.code_digest, EmailAuthentication.code_digest(code, binding))
          matched = authentication
        else
          authentication.increment!(:code_attempts)
        end
      end
      matched || raise(Failure.new("確認コードが正しくないか、期限が切れています。メールを送り直してください", :unauthorized, code: :invalid_login_code))
    end

    def verify_token!(raw_token, expected_purpose:)
      verify_authentication!(EmailAuthentication.find_by(token: Digest::SHA256.hexdigest(raw_token)), expected_purpose:)
    end

    def verify_authentication!(pending, expected_purpose:)
      now = Time.current
      verified_user = nil
      failure = nil
      authentication = nil
      reservation = nil

      ActiveRecord::Base.transaction do
        # Registration requests also take the invite lock before replacing its pending links.
        OrganizationInvite.find(pending.organization_invite_id).lock_for_use! if pending&.registration? && pending.organization_invite_id
        authentication = pending && EmailAuthentication.lock.find_by(id: pending.id)
        validate_authentication!(authentication, now)
        validate_authentication_purpose!(authentication, expected_purpose) if expected_purpose.present?

        if authentication.organization_signup_link_id
          reservation = SignupLinkRegistration.new.complete(authentication)
          mark_authentication_used!(authentication, now)
          verified_user = reservation.registrant_user
          next
        end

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
          reservation = invite.organization_reservation
        else
          create_membership_from_invite!(invite, user, now)
        end
        invite.update!(used_at: now, used_by_user: user, stand_by_at: nil, stand_by_user: nil)
        mark_authentication_used!(authentication, now)
        verified_user = user
      end

      raise failure if failure

      VerificationResult.new(verified_user, authentication.organization_invite, authentication.purpose, reservation)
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

    def validate_user_for_registration!(user, invite, now)
      return if user.nil?
      raise Failure.new("このユーザーは停止されています", :unauthorized) if user.suspended?
      raise Failure.new("このメールアドレスはすでにこのorganizationへ参加しています", :conflict) if !invite.tenant_creation? && user.organization_memberships.active.exists?(organization: invite.organization)
      raise Failure.new("このメールアドレスは現在検証中です", :conflict) if active_stand_by_on_other_invite?(user, invite, now)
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
      return if user.organization_access?

      raise Failure.new("所属する組織がありません", :forbidden, code: :organization_membership_required)
    end

    def validate_authentication!(authentication, now)
      # この確認の後はセッションを作る。Discord 連携のための本人確認を、ログインに流用させない。
      raise Failure.new("リンクが正しくありません", :unauthorized) if authentication.nil? || authentication.discord_link?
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

    # 同じ招待への再申し込みは送り直しなので数えない。取り消し・期限切れの招待は確認を終えられないので、
    # 再発行された招待での申し込みを妨げない。
    def active_stand_by_on_other_invite?(user, invite, now)
      OrganizationInvite.where(stand_by_user: user, used_at: nil, revoked_at: nil)
                        .where.not(id: invite.id)
                        .where("expires_at > ?", now)
                        .where("stand_by_at > ?", REGISTRATION_STAND_BY_WINDOW.ago(now))
                        .exists?
    end

    def clear_unusable_stand_by!(user, invite, now)
      OrganizationInvite.where(stand_by_user: user, used_at: nil)
                        .where.not(id: invite.id)
                        .where("stand_by_at IS NULL OR stand_by_at <= ? OR revoked_at IS NOT NULL OR expires_at <= ?",
                          REGISTRATION_STAND_BY_WINDOW.ago(now), now)
                        .update_all(stand_by_user_id: nil, stand_by_at: nil, updated_at: now)
    end

    # 置き換える利用者と新しい利用者の両方を更新し得る。別の招待で2人が入れ替わる申し込みと待ち合わないよう、
    # 常に ID の順にロックする。
    def lock_registration_users!(invite, existing_user)
      User.where(id: [ invite.stand_by_user_id, existing_user&.id ].compact).order(:id).lock.load
      existing_user&.reload
    end

    # 誤入力したメールアドレスの仮の利用者が表示名を持ったままだと、正しいアドレスで同じ表示名を使えない。
    # 監査ログが参照するので行は消さない。登録を終えたことのある利用者の情報には触れない。
    def release_replaced_stand_by_user!(invite, next_user)
      previous = invite.stand_by_user
      return if previous.nil? || previous == next_user || !registration_incomplete?(previous)

      previous.update_columns(display_name: nil, organization_id: nil, updated_at: Time.current)
    end

    def registration_incomplete?(user)
      User.registration_incomplete.exists?(id: user.id)
    end
  end
end
