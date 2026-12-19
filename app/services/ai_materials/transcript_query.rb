module AiMaterials
  class TranscriptQuery
    PAGE_SIZE = 100

    def initialize(organization:, source:)
      @source = source
      @jobs = AiAudioJob.where(organization: organization, source_id: source.id, state: "completed")
        .where("processing_options->>'naming_only' = 'true'")
    end

    def runs
      @jobs.order(id: :desc).limit(50).map { |job| run_json(job) }
    end

    def find_job(id)
      @jobs.find(id)
    end

    def run_json(job)
      analyses = AiAudioAnalysis.where(ai_audio_segment_id: job.ai_audio_segments.select(:id))
      complete = analyses.exists? && !analyses.where.not(transcription_state: "succeeded", timed_spans_complete: true).exists?
      { id: job.id, created_at: job.created_at, duration_ms: job.source_duration_ms,
        source_verified: source_verified?(job), needs_retranscription: !complete || !source_verified?(job) }
    end

    def source_verified?(job)
      job.source_sha256.present? && job.source_sha256 == @source.file_hash && job.source_duration_ms.to_i.positive?
    end

    def leaders(job)
      AiAudioTranscriptSpan.joins(ai_audio_analysis: :ai_audio_segment)
        .where(ai_audio_segments: { ai_audio_job_id: job.id })
        .where("ai_audio_transcript_spans.position = COALESCE(ai_audio_transcript_spans.group_position, ai_audio_transcript_spans.position)")
    end

    def page(job, page)
      rows = leaders(job).order("ai_audio_segments.position, ai_audio_transcript_spans.position").offset((page - 1) * PAGE_SIZE).limit(PAGE_SIZE + 1).to_a
      { spans: groups(job, rows.first(PAGE_SIZE)), next_page: rows.size > PAGE_SIZE ? page + 1 : nil }
    end

    def groups(job, rows)
      pairs = rows.filter_map { |row| [ row.ai_audio_analysis_id, row.position ] if row.group_position }
      scope = pairs.empty? ? AiAudioTranscriptSpan.none : AiAudioTranscriptSpan.where([ :ai_audio_analysis_id, :group_position ] => pairs)
      members = scope.order(:position).group_by { |row| [ row.ai_audio_analysis_id, row.group_position ] }
      rows.map do |row|
        group = members.fetch([ row.ai_audio_analysis_id, row.position ], [ row ])
        ranges = TranscriptSpans.merge_ranges(group.flat_map(&:source_ranges))
        { id: row.id, start_ms: ranges.first.first, end_ms: ranges.last.last, source_ranges: ranges,
          text: row.corrected_text || group.map(&:raw_text).join,
          downloadable: source_verified?(job) && group.none? { |member| member.precision == "estimated" } }
      end
    end
  end
end
