module AiMaterials
  class AccessPolicy
    def initialize(user:, organization:)
      @user = user
      @organization = organization
    end

    def enabled?
      return false unless @user && !@user.suspended? && @organization.ai_usage_policy.ai_enabled

      @user.active_membership_for(@organization).present?
    end

    # 処理の入口（drive / batch）から新しい処理を始められるか。閲覧・編集や、始めた処理の再試行は enabled? で判定する。
    # 入口を閉じても、過去の結果の閲覧と始めた処理の続きは止めないため。
    def can_start?(mode)
      enabled? && @organization.ai_usage_policy.processing_mode_enabled?(mode)
    end

    def options
      @options ||= ProcessingOptions.for(@organization)
    end
  end
end
