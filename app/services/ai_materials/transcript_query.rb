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

    # Material intervals are the processing/storage boundaries. Sentences are
    # built separately in original recording order, including across materials.
    def materials_page(job, page)
      segments = job.ai_audio_segments.order(:position).includes(:ai_audio_analysis).offset((page - 1) * PAGE_SIZE).limit(PAGE_SIZE + 1).to_a
      selected = segments.first(PAGE_SIZE)
      ids = selected.map(&:id).to_set
      by_material = Hash.new { |hash, id| hash[id] = [] }
      sentences = []
      each_sentence(job) do |sentence, material_ids|
        sentences << sentence if ids.include?(material_ids.first)
        material_ids.each { |id| by_material[id] << sentence if ids.include?(id) }
      end
      result = SourceAnalysis.result_json(job)
      {
        materials: materials(job, selected, by_material), sentences: sentences, next_page: segments.size > PAGE_SIZE ? page + 1 : nil,
        transcription: result&.fetch(:collection_transcription, nil) || result&.fetch(:transcription, nil),
        summary: result&.dig(:summary, "summary").presence
      }
    end

    def materials(job, segments, sentences = {})
      texts = CollectionReview.final_texts(job.id)
      verified = source_verified?(job)
      segments.filter_map do |segment|
        analysis = segment.ai_audio_analysis
        next unless analysis&.transcription_state == "succeeded" && !analysis.invalid_browser_transcript?

        result = analysis.result_json(collection_transcription: texts[segment.id])
        text = SourceAnalysis.transcript(result)
        next if text.blank?

        {
          id: segment.id, start_ms: segment.start_ms, end_ms: segment.end_ms,
          source_ranges: [ [ segment.start_ms, segment.end_ms ] ], text: text,
          summary: result.dig(:summary, "summary"), title: result.dig(:summary, "filename_title"),
          downloadable: verified && segment.start_ms >= 0 && segment.end_ms <= job.source_duration_ms.to_i,
          sentences: sentences.fetch(segment.id, [])
        }
      end
    end

    # Read correction groups in bounded batches, keeping the unfinished
    # sentence across batches and material boundaries. A pause is not evidence
    # that a sentence ended. Keep the actual source interval including its
    # natural pauses; the raw timed spans retain all discontinuous ranges.
    def each_sentence(job)
      current = nil
      material_ids = []
      flush = lambda do
        yield current, material_ids if current
        current = nil
        material_ids = []
      end
      job.ai_audio_segments.order(:position).includes(:ai_audio_analysis).to_a.each_slice(PAGE_SIZE) do |segments|
        available = segments.filter_map do |segment|
          analysis = segment.ai_audio_analysis
          analysis.id if analysis&.transcription_state == "succeeded" && !analysis.invalid_browser_transcript?
        end.to_set
        rows = leaders(job).where(ai_audio_analysis_id: available.to_a).order("ai_audio_segments.position, ai_audio_transcript_spans.position").to_a
        # Bound tuple queries and avoid loading every correction group's members
        # at once for a long recording.
        units = Hash.new { |hash, id| hash[id] = [] }
        rows.each_slice(1000) do |batch|
          batch.zip(groups(job, batch)).each { |row, unit| units[row.ai_audio_analysis_id] << unit }
        end
        segments.each do |segment|
          analysis = segment.ai_audio_analysis
          unless available.include?(analysis&.id)
            # There is no known text across an untranscribed interval.
            flush.call
            next
          end
          units[analysis.id].each do |unit|
            flush.call if current && sentence_boundary?(current[:text], unit[:text])
            if current
              separator = current[:text].match?(/[A-Za-z0-9]\z/) && unit[:text].match?(/\A[A-Za-z0-9]/) ? " " : ""
              current[:text] << separator << unit[:text]
              current[:end_ms] = [ current[:end_ms], unit[:end_ms] ].max
              current[:source_ranges] = [ [ current[:start_ms], current[:end_ms] ] ]
              current[:downloadable] &&= unit[:downloadable]
            else
              current = unit.merge(text: unit[:text].dup, source_ranges: [ [ unit[:start_ms], unit[:end_ms] ] ])
            end
            material_ids << segment.id unless material_ids.last == segment.id
          end
        end
      end
      flush.call
    end

    def sentence_boundary?(text, following)
      return false unless text.match?(/[。！？!?．.][」』）”’"']*\z/)
      # Decimal points, unlike sentence punctuation, join the surrounding digits.
      return false if text.match?(/[0-9][.．]\z/) && following.match?(/\A[0-9]/)

      true
    end

    def selected_materials(job, ids)
      materials(job, job.ai_audio_segments.where(id: ids).order(:position).includes(:ai_audio_analysis).to_a)
    end

    def selected_sentences(job, ids)
      selected = ids.to_set
      sentences = []
      each_sentence(job) do |sentence, _material_ids|
        sentences << sentence if selected.include?(sentence[:id])
      end
      sentences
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
