class AiAudioJob < ApplicationRecord
  enum :state, { queued: "queued", running: "running", completed: "completed", failed: "failed" }, prefix: true

  belongs_to :organization
  belongs_to :organization_membership
  belongs_to :source, class_name: "DriveItem"
  belongs_to :destination, class_name: "DriveItem", optional: true
  belongs_to :output_folder, class_name: "DriveItem", optional: true
  has_many :ai_audio_segments, dependent: :destroy
  scope :ready_to_split, -> {
    ready = where(state: "queued").where(
      "browser_vad IS NOT NULL OR COALESCE(processing_options->>'detection', '') <> 'browser_vad'"
    )
    ready
  }

  def status_json
    {
      id: id, source_id: source_id, source_name: source.name, destination_id: destination_id,
      output_folder_id: output_folder_id, state: state, error_code: error_code,
      split_stage: state_running? ? split_stage : nil
    }
  end
end
