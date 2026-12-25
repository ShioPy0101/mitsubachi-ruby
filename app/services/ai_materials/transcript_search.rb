module AiMaterials
  # 文字起こしの部分一致検索。ファイルごとに、そのファイルのプレビューが表示する文字起こしを検索する。
  #
  # どの録音（ジョブ）の文字起こしかは、プレビューと同じ順で決める。
  #   1. ファイルが録音の元音声なら、最新の完了した録音（TranscriptQuery#runs の先頭）。
  #      命名のみの録音もここに入る。位置は文章区間の時刻のまま。
  #   2. そうでなければ、ファイルを素材として持つ最新の区間（DriveItemsController#ai_analysis と同じ）。
  #      素材ファイルは元音声の start_ms から切り出されているので、位置は start_ms を引く。
  # ファイルは互いに独立した検索対象で、元音声と素材、境目をまたぐ文章を持つ隣の素材どうしは重複を除かない。
  #
  # 補正が終わっていない録音の文章区間には補正前の AI の出力が入っているので、終わるまで対象にしない。
  # 補正が失敗した録音は、いま表示している本文がそのまま残るので対象にする。
  #
  # 閲覧権限（AccessPolicy）は呼び出し側で確かめる。組織の境界は organization と items の両方で守る。
  class TranscriptSearch
    # 1 ファイルにつき 1 ページで返す一致箇所の数。最初の検索はこの 1 ページ目を含む。
    MATCHES_PER_PAGE = 20

    Page = Struct.new(:rows, :total_count, keyword_init: true)

    # @param organization [Organization] 認可済みの組織
    # @param items [ActiveRecord::Relation<DriveItem>] 検索範囲のファイル（組織・ゴミ箱・フォルダーで絞ったもの）
    # @param query [String] 検索語。空なら何にも一致しない
    def initialize(organization:, items:, query:)
      @organization = organization
      @items = items
      @query = query.to_s.strip
    end

    # 一致したファイルを名前順に 1 ページ返す。
    #
    # @return [Page] rows は { drive_item_id:, match_count:, matches: }
    def files(page:, per_page:)
      return Page.new(rows: [], total_count: 0) if @query.empty?

      # 全件数とページの中身を 1 回の検索から取る。分けると本文の走査が 2 回になる。
      result = select_json(<<~SQL, limit: per_page, offset: (page - 1) * per_page, matches: MATCHES_PER_PAGE)
        , files AS (
          SELECT drive_item_id, count(*) AS match_count FROM hits GROUP BY drive_item_id
        ), selected AS (
          SELECT files.*, item.name FROM files JOIN drive_items AS item ON item.id = files.drive_item_id
          ORDER BY item.name, files.drive_item_id LIMIT :limit OFFSET :offset
        ), numbered AS (
          SELECT hits.*, row_number() OVER (PARTITION BY hits.drive_item_id ORDER BY hits.position) AS number
          FROM hits WHERE hits.drive_item_id IN (SELECT drive_item_id FROM selected)
        )
        SELECT json_build_object(
          'total_count', (SELECT count(*) FROM files),
          'rows', (SELECT COALESCE(json_agg(json_build_object(
            'drive_item_id', selected.drive_item_id, 'match_count', selected.match_count,
            'matches', (SELECT json_agg(#{MATCH_JSON} ORDER BY hit.position) FROM numbered AS hit #{TEXT_JOIN}
              WHERE hit.drive_item_id = selected.drive_item_id AND hit.number <= :matches)
          ) ORDER BY selected.name, selected.drive_item_id), '[]'::json) FROM selected))
      SQL
      Page.new(rows: result.fetch(:rows), total_count: result.fetch(:total_count))
    end

    # items の一致箇所を録音の順に 1 ページ返す（1 つのファイルに絞って、files の続きを読むため）。
    #
    # @return [Page] rows は { start_ms:, end_ms:, text:, precise: }。時刻はファイルの先頭から
    def matches(page:)
      return Page.new(rows: [], total_count: 0) if @query.empty?

      result = select_json(<<~SQL, limit: MATCHES_PER_PAGE, offset: (page - 1) * MATCHES_PER_PAGE)
        SELECT json_build_object('total_count', (SELECT count(*) FROM hits),
          'rows', (SELECT COALESCE(json_agg(#{MATCH_JSON} ORDER BY hit.position), '[]'::json)
            FROM (SELECT * FROM hits ORDER BY position LIMIT :limit OFFSET :offset) AS hit #{TEXT_JOIN}))
      SQL
      Page.new(rows: result.fetch(:rows), total_count: result.fetch(:total_count))
    end

    private

    MATCH_JSON = "json_build_object('start_ms', hit.start_ms, 'end_ms', hit.end_ms, " \
      "'text', COALESCE(edited.text, sentence.text), 'precise', sentence.precise)".freeze
    # 「の」のような語は組織の文章の多くに一致する。本文は、返す一致箇所の分だけ最後に読む。
    TEXT_JOIN = "JOIN ai_audio_transcript_sentences AS sentence ON sentence.id = hit.sentence_id " \
      "LEFT JOIN edited ON edited.sentence_id = hit.sentence_id".freeze
    private_constant :MATCH_JSON, :TEXT_JOIN

    # 編集の無い文と編集された文を UNION ALL に分ける。COALESCE した 1 つの式で比べると、後から
    # lower(text) に pg_trgm などのインデックスを足しても使われない。検索語の比べ方を変えるときは、
    # 両方の枝とインデックスの式を揃えること。
    #
    # 区間との重なりは TranscriptQuery#overlaps? と同じ（長さ 0 の文章は、含まれる区間に重なる）。
    HITS_SQL = <<~SQL.freeze
      edited AS MATERIALIZED (
        #{CurrentSentences::EDITED_SQL} AND edit.ai_audio_job_id IN (SELECT job_id FROM transcripts)
      ), matched AS MATERIALIZED (
        SELECT sentence.id, sentence.ai_audio_job_id, sentence.position, sentence.start_ms, sentence.end_ms
        FROM ai_audio_transcript_sentences AS sentence
        WHERE sentence.ai_audio_job_id IN (SELECT job_id FROM transcripts) AND lower(sentence.text) LIKE :pattern
          AND NOT EXISTS (SELECT 1 FROM edited WHERE edited.sentence_id = sentence.id)
        UNION ALL
        SELECT sentence.id, sentence.ai_audio_job_id, sentence.position, sentence.start_ms, sentence.end_ms
        FROM edited JOIN ai_audio_transcript_sentences AS sentence ON sentence.id = edited.sentence_id
        WHERE lower(edited.text) LIKE :pattern
      ), hits AS MATERIALIZED (
        SELECT transcripts.drive_item_id, matched.id AS sentence_id, matched.position, matched.start_ms, matched.end_ms
        FROM transcripts JOIN matched ON matched.ai_audio_job_id = transcripts.job_id
        WHERE transcripts.segment_start_ms IS NULL AND EXISTS (
          SELECT 1 FROM ai_audio_segments AS segment WHERE segment.ai_audio_job_id = transcripts.job_id
            AND (matched.start_ms < segment.end_ms AND matched.end_ms > segment.start_ms
              OR matched.start_ms = matched.end_ms AND matched.start_ms = segment.start_ms))
        UNION ALL
        SELECT transcripts.drive_item_id, matched.id, matched.position,
          GREATEST(matched.start_ms - transcripts.segment_start_ms, 0),
          LEAST(matched.end_ms, transcripts.segment_end_ms) - transcripts.segment_start_ms
        FROM transcripts JOIN matched ON matched.ai_audio_job_id = transcripts.job_id
        WHERE matched.start_ms < transcripts.segment_end_ms AND matched.end_ms > transcripts.segment_start_ms
          OR matched.start_ms = matched.end_ms AND matched.start_ms = transcripts.segment_start_ms
      )
    SQL
    private_constant :HITS_SQL

    def select_json(sql, **binds)
      pattern = "%#{ApplicationRecord.sanitize_sql_like(@query.downcase)}%"
      statement = ApplicationRecord.sanitize_sql_array([ "#{transcripts_sql}, #{HITS_SQL}#{sql}", { pattern: pattern, **binds } ])
      JSON.parse(ApplicationRecord.connection.select_value(statement, "AI transcript search"), symbolize_names: true)
    end

    # 検索範囲のファイルと、それぞれが表示する録音。素材では元音声の上の区間も持つ。
    def transcripts_sql
      <<~SQL
        WITH items AS (#{@items.reselect(:id).to_sql}),
        source_runs AS (#{source_runs.to_sql}),
        latest_segments AS (#{latest_segments.to_sql}),
        settled_jobs AS (#{settled_jobs.to_sql}),
        transcripts AS MATERIALIZED (
          SELECT items.id AS drive_item_id, run.id AS job_id, NULL::bigint AS segment_start_ms, NULL::bigint AS segment_end_ms
          FROM items JOIN source_runs AS run ON run.source_id = items.id
          WHERE run.id IN (SELECT id FROM settled_jobs)
          UNION ALL
          SELECT items.id, segment.ai_audio_job_id, segment.start_ms, segment.end_ms
          FROM items JOIN latest_segments AS segment ON segment.drive_item_id = items.id
          JOIN ai_audio_analyses AS analysis ON analysis.ai_audio_segment_id = segment.id AND analysis.transcription_state = 'succeeded'
          WHERE segment.ai_audio_job_id IN (SELECT id FROM settled_jobs)
            AND NOT EXISTS (SELECT 1 FROM source_runs AS run WHERE run.source_id = items.id)
        )
      SQL
    end

    # 新しい録音が補正の途中でも、前の録音には戻さない。プレビューは新しい録音を開くため。
    def source_runs
      TranscriptQuery.completed_jobs(@organization).where("source_id IN (SELECT id FROM items)")
        .select("DISTINCT ON (source_id) id, source_id").order(:source_id, id: :desc)
    end

    # 分割の途中の録音も含めて最新を選ぶ（プレビューと同じ）。対象にするかは settled_jobs で決める。
    def latest_segments
      AiAudioSegment.joins(:ai_audio_job).where(ai_audio_jobs: { organization_id: @organization.id })
        .where("ai_audio_segments.drive_item_id IN (SELECT id FROM items)")
        .select("DISTINCT ON (ai_audio_segments.drive_item_id) ai_audio_segments.*").order(:drive_item_id, id: :desc)
    end

    def settled_jobs
      active = AiAudioAnalysis.joins(:ai_audio_segment)
        .where("ai_audio_segments.ai_audio_job_id = ai_audio_jobs.id")
        .where("ai_audio_analyses.transcription_state IN ('queued', 'running') OR ai_audio_analyses.summary_state IN ('queued', 'running')")
      jobs = TranscriptQuery.completed_jobs(@organization).where.not(active.arel.exists)
      CollectionReview.without_unfinished(jobs).select(:id)
    end
  end
end
