module AiMaterials
  class TranscriptQuery
    PAGE_SIZE = 100

    def initialize(organization:, source:)
      @source = source
      @jobs = AiAudioJob.where(organization: organization, source_id: source.id, state: "completed")
        .where("processing_options->>'transcription' IS DISTINCT FROM 'none'")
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

    # The original timed rows remain the source of truth. The preview exposes
    # source-material intervals, with sentence/utterance boundaries derived
    # from punctuation and pauses, without replacing provider timestamps.
    def materials_page(job, page)
      segments = job.ai_audio_segments.order(:position).includes(:ai_audio_analysis).offset((page - 1) * PAGE_SIZE).limit(PAGE_SIZE + 1).to_a
      result = SourceAnalysis.result_json(job)
      {
        materials: materials(job, segments.first(PAGE_SIZE)), next_page: segments.size > PAGE_SIZE ? page + 1 : nil,
        transcription: result&.fetch(:collection_transcription, nil) || result&.fetch(:transcription, nil),
        summary: result&.dig(:summary, "summary").presence
      }
    end

    def materials(job, segments)
      analyses = segments.filter_map(&:ai_audio_analysis)
      rows = leaders(job).where(ai_audio_analysis_id: analyses.map(&:id)).order(:position).to_a.group_by(&:ai_audio_analysis_id)
      texts = CollectionReview.final_texts(job.id)
      verified = source_verified?(job)
      segments.filter_map do |segment|
        analysis = segment.ai_audio_analysis
        next unless analysis&.transcription_state == "succeeded" && !analysis.invalid_browser_transcript?

        result = analysis.result_json(collection_transcription: texts[segment.id])
        text = SourceAnalysis.transcript(result)
        next if text.blank?

        sentences = sentences_for(groups(job, rows.fetch(analysis.id, [])))
        {
          id: segment.id, start_ms: segment.start_ms, end_ms: segment.end_ms,
          source_ranges: [ [ segment.start_ms, segment.end_ms ] ], text: text,
          summary: result.dig(:summary, "summary"), title: result.dig(:summary, "filename_title"),
          downloadable: verified && segment.start_ms >= 0 && segment.end_ms <= job.source_duration_ms.to_i,
          sentences: sentences
        }
      end
    end

    # A corrected group may cover several raw words. Keep that group intact;
    # punctuation and audible pauses, rather than a fixed duration, close an utterance.
    def sentences_for(units)
      sentences = []
      units.each do |unit|
        current = sentences.last
        if current && !current[:text].match?(/[。！？!?．.][」』）”’"']*\z/) && unit[:start_ms] - current[:end_ms] < 900
          separator = current[:text].match?(/[A-Za-z0-9]\z/) && unit[:text].match?(/\A[A-Za-z0-9]/) ? " " : ""
          current[:text] += separator + unit[:text]
          current[:end_ms] = [ current[:end_ms], unit[:end_ms] ].max
          current[:source_ranges] = [ [ current[:start_ms], current[:end_ms] ] ]
          current[:downloadable] &&= unit[:downloadable]
        else
          sentences << unit.merge(source_ranges: [ [ unit[:start_ms], unit[:end_ms] ] ])
        end
      end
      sentences
    end

    def selected_materials(job, ids)
      materials(job, job.ai_audio_segments.where(id: ids).order(:position).includes(:ai_audio_analysis).to_a)
    end

    def selected_sentences(job, ids)
      selected = leaders(job).where(id: ids).pluck(:ai_audio_analysis_id)
      segments = job.ai_audio_segments.joins(:ai_audio_analysis).where(ai_audio_analyses: { id: selected }).includes(:ai_audio_analysis)
      materials(job, segments).flat_map { |material| material[:sentences] }.select { |sentence| ids.include?(sentence[:id]) }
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
