# 追記だけの履歴。作ったリビジョンは変えない。
class AiAudioTranscriptRevision < ApplicationRecord
  belongs_to :ai_audio_transcript_edit
  belongs_to :user, optional: true

  def readonly?
    persisted?
  end
end
