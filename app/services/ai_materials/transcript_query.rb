module AiMaterials
  class TranscriptQuery
    PAGE_SIZE = 100

    # 文字起こしを表示できる録音。検索（TranscriptSearch）も同じ録音を対象にする。
    def self.completed_jobs(organization)
      AiAudioJob.where(organization: organization, state: "completed")
        .where("processing_options->>'transcription' IS DISTINCT FROM 'none'")
    end

    def initialize(organization:, source:)
      @source = source
      @jobs = self.class.completed_jobs(organization).where(source_id: source.id)
    end

    def runs
      @jobs.order(id: :desc).limit(50).map { |job| run_json(job) }
    end

    def find_job(id)
      @jobs.find(id)
    end

    # A run needs another transcription only when its transcription did not
    # finish or the recording changed. Words without a trusted time do not:
    # where they lie is shown as uncertain, not treated as a failure.
    def run_json(job)
      analyses = AiAudioAnalysis.where(ai_audio_segment_id: job.ai_audio_segments.select(:id))
      complete = analyses.exists? && !analyses.where.not(transcription_state: "succeeded").exists?
      { id: job.id, created_at: job.created_at, duration_ms: job.source_duration_ms,
        source_verified: source_verified?(job), needs_retranscription: !complete || !source_verified?(job) }
    end

    def source_verified?(job)
      job.source_sha256.present? && job.source_sha256 == @source.file_hash && job.source_duration_ms.to_i.positive?
    end

    # Word units: a word, or the words one correction covers (by its first word).
    def leaders(job)
      job.ai_audio_transcript_words.where("group_leader_id IS NULL OR group_leader_id = id")
    end

    def page(job, page)
      rows = leaders(job).order(:origin_ms, :position).offset((page - 1) * PAGE_SIZE).limit(PAGE_SIZE + 1).to_a
      { spans: groups(job, rows.first(PAGE_SIZE)), next_page: rows.size > PAGE_SIZE ? page + 1 : nil }
    end

    # Material intervals are the processing/storage boundaries. Sentences are
    # built on the whole recording, across materials; each material lists the
    # sentences that reach into it.
    def materials_page(job, page)
      sentences = sentences(job)
      segments = job.ai_audio_segments.order(:position).includes(:ai_audio_analysis).offset((page - 1) * PAGE_SIZE).limit(PAGE_SIZE + 1).to_a
      selected = segments.first(PAGE_SIZE)
      ids = selected.map(&:id).to_set
      by_material = selected.to_h { |segment| [ segment.id, [] ] }
      first = []
      every = job.ai_audio_segments.order(:start_ms).to_a
      sentences.each do |sentence|
        reached = every.select { |segment| overlaps?(sentence, segment) }
        # A sentence is listed once, under the first material it reaches into.
        first << sentence if reached.any? && ids.include?(reached.first.id)
        reached.each { |segment| by_material[segment.id] << sentence if ids.include?(segment.id) }
      end
      result = SourceAnalysis.result_json(job)
      {
        materials: materials(job, selected, by_material), sentences: first, next_page: segments.size > PAGE_SIZE ? page + 1 : nil,
        transcription: result&.fetch(:collection_transcription, nil) || result&.fetch(:transcription, nil),
        summary: result&.dig(:summary, "summary").presence
      }
    end

    # ダウンロード対象を選ぶための、録音のすべての素材区間（materials_page に並ぶものと同じ）。本文は含めない。
    def material_ranges(job)
      segments = job.ai_audio_segments.order(:start_ms, :position).includes(:ai_audio_analysis).limit(TranscriptExport::MAX_SELECTION).to_a
      { materials: materials(job, segments).map { |material| material.slice(:id, :start_ms, :end_ms, :downloadable) } }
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

    # The recording's sentences, built from its words (TranscriptSentences).
    def sentences(job)
      TranscriptSentences.rebuild!(job) if !job.ai_audio_transcript_sentences.exists? && job.ai_audio_transcript_words.exists?
      verified = source_verified?(job)
      CurrentSentences.for(job).map do |sentence|
        { id: sentence.id, start_ms: sentence.start_ms, end_ms: sentence.end_ms, source_ranges: [ [ sentence.start_ms, sentence.end_ms ] ],
          text: sentence.current_text, revision: sentence.current_revision, precise: sentence.precise,
          downloadable: verified && sentence.end_ms <= job.source_duration_ms.to_i }
      end
    end

    # ファイルのプレビューに出す文章区間。時刻はファイルの先頭から。分割した素材は元音声の start_ms から
    # 切り出したファイルなので、その素材に重なる文章だけを start_ms を引いて返す。境目をまたぐ文章は、
    # 重なるどの素材にも全文を返す（素材ごとに独立して読めるように）。人の編集は元音声と同じものが見える。
    def self.file_sentences(segment)
      job = segment.ai_audio_job
      query = new(organization: job.organization, source: job.source)
      sentences = query.sentences(job).map { |sentence| sentence.slice(:start_ms, :end_ms, :text, :revision, :precise) }
      return sentences if job.naming_only?

      sentences.select { |sentence| query.overlaps?(sentence, segment) }.map do |sentence|
        sentence.merge(start_ms: [ sentence[:start_ms], segment.start_ms ].max - segment.start_ms,
          end_ms: [ sentence[:end_ms], segment.end_ms ].min - segment.start_ms)
      end
    end

    # A sentence of zero length (a point) reaches the material it lies in.
    def overlaps?(sentence, segment)
      from, to = sentence.values_at(:start_ms, :end_ms)
      from == to ? from >= segment.start_ms && from < segment.end_ms : from < segment.end_ms && to > segment.start_ms
    end

    def selected_materials(job, ids)
      materials(job, job.ai_audio_segments.where(id: ids).order(:position).includes(:ai_audio_analysis).to_a)
    end

    def selected_sentences(job, ids)
      selected = ids.to_set
      sentences(job).select { |sentence| selected.include?(sentence[:id]) }
    end

    def groups(job, rows)
      leaders = rows.filter_map { |row| row.id if row.group_leader_id }
      members = leaders.empty? ? {} : job.ai_audio_transcript_words.where(group_leader_id: leaders).order(:origin_ms, :position).group_by(&:group_leader_id)
      verified = source_verified?(job)
      rows.map do |row|
        group = members.fetch(row.id, [ row ])
        start_ms = group.map { |word| [ word.start_ms, word.bound_start_ms ].compact.min }.min
        end_ms = group.map { |word| [ word.end_ms, word.start_ms, word.bound_end_ms ].compact.max }.max
        { id: row.id, start_ms: start_ms, end_ms: end_ms, source_ranges: [ [ start_ms, end_ms ] ],
          text: row.corrected_text&.strip.presence || TranscriptWords.text(group), precise: group.all? { |word| word.timing == "timed" },
          downloadable: verified && end_ms <= job.source_duration_ms.to_i }
      end
    end
  end
end
