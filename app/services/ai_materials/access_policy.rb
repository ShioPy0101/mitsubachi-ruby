module AiMaterials
  class AccessPolicy
    def initialize(user:, organization:)
      @user = user
      @organization = organization
    end

    def capabilities
      %i[view upload split analyze search].index_with { |operation| allowed?(operation) }
    end

    def allowed?(operation)
      return false unless options.fetch("enabled") && settings&.enabled?

      case operation
      when :view then true
      when :upload then settings.can_upload?
      when :split then settings.can_split?
      when :analyze then settings.can_analyze? && !@organization.ai_material_tenant_setting&.analysis_paused?
      else false
      end
    end

    def organizing?
      allowed?(:split)
    end

    def run_options
      allowed?(:analyze) ? options : options.merge("transcription" => "none", "gemini" => false)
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
