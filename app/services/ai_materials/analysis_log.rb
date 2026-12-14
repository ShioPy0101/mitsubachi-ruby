module AiMaterials
  module AnalysisLog
    def self.record(analysis, event, operation, **metadata)
      job = analysis.ai_audio_segment.ai_audio_job
      AiAuditEvent.create!(organization_id: job.organization_id, actor_user_id: job.organization_membership.user_id,
        audio_job_id: job.id, analysis_id: analysis.id, event: event, operation: operation, details: metadata)
      Rails.logger.info({ event: "audio_analysis.#{event}", analysis_id: analysis.id, audio_job_id: job.id,
        organization_id: job.organization_id, operation: operation, **metadata.except(:provider_posts) }.to_json)
    end
  end
end
