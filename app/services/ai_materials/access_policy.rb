module AiMaterials
  class AccessPolicy
    def initialize(user:, organization:)
      @user = user
      @organization = organization
    end

    def allowed?(operation)
      return false unless options.fetch("enabled") && settings&.enabled?

      case operation
      when :upload then settings.can_upload?
      when :split then settings.can_split?
      else false
      end
    end

    def options
      @options ||= ProcessingOptions.for(@organization)
    end

    private

    def settings
      return @settings if defined?(@settings)
      return if @user.nil? || @user.suspended?

      @settings = @user.active_membership_for(@organization)&.ai_material_membership_setting
    end
  end
end
