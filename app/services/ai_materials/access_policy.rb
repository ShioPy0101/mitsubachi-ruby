module AiMaterials
  class AccessPolicy
    def initialize(user:, organization:)
      @user = user
      @organization = organization
    end

    def allowed?(operation)
      return false if @user.nil? || @user.suspended?

      membership = @user.active_membership_for(@organization)
      member_settings = membership&.ai_material_membership_setting
      tenant_settings = @organization.ai_material_tenant_setting
      return false unless member_settings&.enabled? && tenant_settings&.enabled?

      case operation
      when :view then true
      when :upload then member_settings.can_upload?
      when :split then member_settings.can_split?
      when :analyze then member_settings.can_analyze? && !tenant_settings.analysis_paused?
      else false
      end
    end
  end
end
