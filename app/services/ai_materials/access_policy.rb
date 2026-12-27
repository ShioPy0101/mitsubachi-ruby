module AiMaterials
  # 組織の AI 機能の認可。閲覧（viewable?）と、編集・再試行・開始などの操作（enabled? / can_start?）を分けて判定する。
  #
  # システム管理者は所属が無くても閲覧できるが、操作には一般の利用者と同じく有効な所属が要る。操作は所属
  # （OrganizationMembership）を処理の持ち主・配分・監査の単位にしているため、閲覧のための例外を操作に広げない。
  # 新しい操作の入口が判定を選び忘れても権限が広がらないよう、従来からある enabled? を厳しい側のまま残す。
  class AccessPolicy
    def initialize(user:, organization:)
      @user = user
      @organization = organization
    end

    # 結果を編集し、始めた処理を続けられるか。
    def enabled?
      available? && member?
    end

    # 保存済みの結果と処理の履歴を閲覧できるか。AI の利用を止めた組織では、所属する利用者と同じくシステム管理者も閲覧できない。
    def viewable?
      available? && (@user.system_admin? || member?)
    end

    # 組織のほかのメンバーが始めた処理も閲覧できるか。システム管理者以外は、本人の処理だけを閲覧できる。
    def views_all_members?
      viewable? && @user.system_admin?
    end

    # 処理の入口（drive / batch）から新しい処理を始められるか。編集や、始めた処理の再試行は enabled? で判定する。
    # 入口を閉じても、過去の結果の閲覧と始めた処理の続きは止めないため。
    def can_start?(mode)
      enabled? && @organization.ai_usage_policy.processing_mode_enabled?(mode)
    end

    def options
      @options ||= ProcessingOptions.for(@organization)
    end

    private

    def available?
      @user.present? && !@user.suspended? && @organization.ai_usage_policy.ai_enabled
    end

    def member?
      @user.active_membership_for(@organization).present?
    end
  end
end
