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
      return false unless @organization.ai_material_tenant_setting&.materials_allowed? && active_membership?

      case operation
      when :view, :upload, :split then true
      when :analyze then options["transcription"] != "none"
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

    def active_membership?
      return @active_membership if defined?(@active_membership)

      @active_membership = @user.present? && !@user.suspended? &&
        @user.active_membership_for(@organization).present?
    end
  end
end
