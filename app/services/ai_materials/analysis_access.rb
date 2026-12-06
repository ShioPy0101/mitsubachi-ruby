module AiMaterials
  class AnalysisAccess
    FLAGS = {
      "browser_transcription" => "audio_browser_transcription",
      "transcription" => "audio_cloud_transcription",
      "summary" => "audio_ai_summary"
    }.freeze

    def self.allowed?(membership, operation)
      return false unless membership&.active?

      organization = membership.organization
      policy = AccessPolicy.new(user: membership.user, organization: organization)
      policy.allowed?(:analyze) && FeatureFlags::Evaluator.new(organization: organization)
        .enabled?("audio_material_management", FLAGS.fetch(operation))
    end
  end
end
