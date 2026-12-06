class AiAuditEvent < ApplicationRecord
  FEATURES = %w[
    ai_material_management audio_material_management audio_material_upload audio_auto_split audio_browser_vad
    audio_transcription audio_browser_transcription audio_cloud_transcription audio_ai_summary audio_search
  ].freeze

  belongs_to :organization, optional: true
  belongs_to :actor_user, class_name: "User", optional: true

  def audit_json(include_system_usage: false)
    visible_details = details
    if !include_system_usage && details["limit_scope"] == "system"
      # システム全体の使用量には別組織の使用量が含まれる。
      visible_details = details.except("limit_used")
    end
    {
      id: id, created_at: created_at, organization_id: organization_id, actor_user_id: actor_user_id,
      audio_job_id: audio_job_id, analysis_id: analysis_id, event: event, operation: operation, details: visible_details
    }
  end
end
