class AiAuditEvent < ApplicationRecord
  FEATURES = %w[
    ai_material_management audio_material_management audio_material_upload audio_auto_split audio_browser_vad
    audio_transcription audio_browser_transcription audio_cloud_transcription audio_ai_summary audio_search
  ].freeze

  belongs_to :organization, optional: true
  belongs_to :actor_user, class_name: "User", optional: true

  def audit_json
    {
      id: id, created_at: created_at, organization_id: organization_id, actor_user_id: actor_user_id,
      audio_job_id: audio_job_id, analysis_id: analysis_id, event: event, operation: operation, details: details
    }
  end
end
