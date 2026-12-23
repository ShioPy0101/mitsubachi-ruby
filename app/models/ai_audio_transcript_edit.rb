class AiAudioTranscriptEdit < ApplicationRecord
  belongs_to :ai_audio_job
  has_many :revisions, -> { order(:number) }, class_name: "AiAudioTranscriptRevision", dependent: :delete_all

  def head
    revisions.find_by(number: head_number) if head_number.positive?
  end

  def text_at(number)
    number.zero? ? original_text : revisions.find_by!(number: number).text
  end
end
