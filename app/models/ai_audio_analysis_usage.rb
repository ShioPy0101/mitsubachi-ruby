class AiAudioAnalysisUsage < ApplicationRecord
  belongs_to :ai_audio_analysis
  belongs_to :organization
  belongs_to :organization_membership
end
