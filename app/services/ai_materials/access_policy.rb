module AiMaterials
  class AccessPolicy
    FEATURE_KEYS = {
      upload: "audio_material_upload",
      split: "audio_auto_split",
      analyze: "audio_transcription",
      search: "audio_search"
    }.freeze

    def initialize(user:, organization:)
      @user = user
      @organization = organization
    end

    def capabilities
      operations = %i[view upload split analyze search]
      member_settings = active_settings
      return operations.index_with(false) unless member_settings&.enabled?

      states = evaluator.snapshot([ "ai_material_management", *FEATURE_KEYS.values ])
      operations.index_with { |operation| permitted?(operation, member_settings, states) }
    end

    def allowed?(operation)
      member_settings = active_settings
      return false unless member_settings&.enabled?

      states = evaluator.snapshot([ "ai_material_management", FEATURE_KEYS[operation] ].compact)
      permitted?(operation, member_settings, states)
    end

    private

    def active_settings
      return if @user.nil? || @user.suspended?

      @user.active_membership_for(@organization)&.ai_material_membership_setting
    end

    def evaluator
      FeatureFlags::Evaluator.new(organization: @organization)
    end

    def permitted?(operation, member_settings, states)
      return false unless states["ai_material_management"]
      return false if FEATURE_KEYS.key?(operation) && !states[FEATURE_KEYS.fetch(operation)]

      case operation
      when :view then true
      when :upload then member_settings.can_upload?
      when :split then member_settings.can_split?
      when :analyze then member_settings.can_analyze? && !@organization.ai_material_tenant_setting&.analysis_paused?
      when :search then true
      else false
      end
    end
  end
end
