module AiMaterials
  module AnalysisAccess
    OPERATIONS = %w[browser_transcription transcription summary].freeze

    def self.allowed?(membership, operation)
      return false unless membership&.active? && OPERATIONS.include?(operation)

      policy = AccessPolicy.new(user: membership.user, organization: membership.organization)
      policy.allowed?(:analyze)
    end
  end
end
