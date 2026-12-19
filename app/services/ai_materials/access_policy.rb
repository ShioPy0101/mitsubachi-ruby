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

    def options
      @options ||= ProcessingOptions.for(@organization)
    end
  end
end
