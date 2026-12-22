class CreateAiAudioTranscriptWords < ActiveRecord::Migration[8.1]
  # 文字起こしを録音（ジョブ）単位の語として持つ。プロバイダーから得た値（text・language・provider_*）と、
  # Mitsubachi が導いた値（timing・start/end・bound・素材への帰属）を別の列に置き、後者で前者を上書きしない。
  # 時刻の無い語・ゼロ長の語（点）・素材の決まらない語もそのまま保持する。
  def up
    create_table :ai_audio_transcript_words do |t|
      t.references :ai_audio_job, null: false, foreign_key: { on_delete: :cascade }, index: false
      # どの要求の答えか：一括文字起こしのバッチ、または素材ごとの文字起こし（ブラウザ・旧経路）の解析。
      t.references :ai_audio_transcription_batch, foreign_key: { on_delete: :cascade }, index: { name: "idx_audio_transcript_word_batch" }
      t.references :ai_audio_analysis, foreign_key: { on_delete: :cascade }, index: { name: "idx_audio_transcript_word_analysis" }
      # 録音の中での順序：答えた要求の音声が元音声のどこから始まるか（origin_ms）と、答えの中の順番。
      t.bigint :origin_ms, null: false
      t.integer :position, null: false
      t.text :text, null: false
      t.string :language
      # プロバイダーが付けた時刻（送った音声の上の値）。受け取ったまま。
      t.bigint :provider_start_ms
      t.bigint :provider_end_ms
      t.boolean :timing_unreadable, null: false, default: false
      # 時刻の扱い：timed（元音声の時刻として信頼できる）、unordered（順序と矛盾）、outside（音声の外）、untimed（時刻なし）。
      t.string :timing, null: false
      # 時刻の出所：provider（プロバイダーの時刻を Mitsubachi が戻した）、reported（別の部品が補正済みで報告した）、
      # legacy（移行前の行。出所の記録が無い）。
      t.string :time_basis, null: false
      t.bigint :start_ms
      t.bigint :end_ms
      # 語が元音声のどこにあるはずかの推定（再生・書き出し用）。時刻としては扱わない。
      t.bigint :bound_start_ms, null: false
      t.bigint :bound_end_ms, null: false
      # 素材への帰属。決まらない語は NULL のまま。attribution はその根拠。
      t.references :ai_audio_segment, foreign_key: { on_delete: :nullify }, index: { name: "idx_audio_transcript_word_segment" }
      t.string :attribution
      # 補正：まとまりの先頭の語の id と、先頭に置く補正後の文。
      t.bigint :group_leader_id
      t.text :corrected_text
      # 全体補正が示した文の始まり（true）・続き（false）。補正の無い語は NULL。
      t.boolean :review_start
      t.integer :sentence_position
      t.timestamps
    end
    add_index :ai_audio_transcript_words, [ :ai_audio_job_id, :origin_ms, :position ], unique: true, name: "idx_audio_transcript_word_order"
    add_index :ai_audio_transcript_words, [ :ai_audio_job_id, :sentence_position ], name: "idx_audio_transcript_word_sentence"
    add_check_constraint :ai_audio_transcript_words, "num_nonnulls(ai_audio_transcription_batch_id, ai_audio_analysis_id) = 1", name: "ai_audio_transcript_word_producer"
    add_check_constraint :ai_audio_transcript_words, "position > 0 AND origin_ms >= 0", name: "ai_audio_transcript_word_order"
    add_check_constraint :ai_audio_transcript_words,
      "(start_ms IS NULL OR start_ms >= 0) AND (end_ms IS NULL OR (start_ms IS NOT NULL AND end_ms >= start_ms)) AND " \
      "bound_start_ms >= 0 AND bound_end_ms >= bound_start_ms AND ((timing = 'timed') = (start_ms IS NOT NULL))",
      name: "ai_audio_transcript_word_times"
    add_check_constraint :ai_audio_transcript_words, "timing IN ('timed', 'unordered', 'outside', 'untimed')", name: "ai_audio_transcript_word_timing"
    add_check_constraint :ai_audio_transcript_words, "time_basis IN ('provider', 'reported', 'legacy')", name: "ai_audio_transcript_word_time_basis"
    add_check_constraint :ai_audio_transcript_words,
      "(ai_audio_segment_id IS NULL) = (attribution IS NULL) AND (attribution IS NULL OR attribution IN ('producer', 'time', 'bounds'))",
      name: "ai_audio_transcript_word_attribution"

    # 文は語から作る派生物。区切りの根拠（start_basis）と、再生・書き出しに使う範囲を持つ。
    create_table :ai_audio_transcript_sentences do |t|
      t.references :ai_audio_job, null: false, foreign_key: { on_delete: :cascade }, index: false
      t.integer :position, null: false
      t.text :text, null: false
      t.bigint :start_ms, null: false
      t.bigint :end_ms, null: false
      # 全ての語が信頼できる時刻を持つ（範囲に推定を含まない）。
      t.boolean :precise, null: false
      t.string :start_basis, null: false
      t.integer :word_count, null: false
    end
    add_index :ai_audio_transcript_sentences, [ :ai_audio_job_id, :position ], unique: true, name: "idx_audio_transcript_sentence_position"
    add_check_constraint :ai_audio_transcript_sentences, "position > 0 AND start_ms >= 0 AND end_ms >= start_ms AND word_count > 0", name: "ai_audio_transcript_sentence_bounds"
    add_check_constraint :ai_audio_transcript_sentences, "start_basis IN ('first', 'review', 'punctuation', 'limit', 'gap')", name: "ai_audio_transcript_sentence_basis"

    # バッチは元音声の範囲を指す。どの素材の利用量・完了に関わるかを segment_ids に持つ。
    add_column :ai_audio_transcription_batches, :segment_ids, :bigint, array: true, null: false, default: []
    add_column :ai_audio_transcription_batches, :exclusive, :boolean, null: false, default: false

    migrate_material_json
    migrate_spans
    migrate_batches
    drop_table :ai_audio_transcript_spans
    # 語の時刻の確かさは語ごとに持つ。素材単位の「全て正確」の印は使わない。
    remove_column :ai_audio_analyses, :timed_spans_complete
  end

  def down
    raise ActiveRecord::IrreversibleMigration
  end

  private

  # 旧 spans が素材の文字起こしを全ては持てなかった素材（時刻の不正確な語を捨てていた）は、全ての語を残している
  # 素材の JSON（transcription_segments）から語にする。時刻は素材の先頭からの秒。推定の時刻・素材の外の時刻は
  # 時刻として扱わない。
  def migrate_material_json
    execute <<~SQL
      INSERT INTO ai_audio_transcript_words (ai_audio_job_id, ai_audio_analysis_id, origin_ms, position, text,
        timing, time_basis, start_ms, end_ms, bound_start_ms, bound_end_ms, ai_audio_segment_id, attribution, created_at, updated_at)
      SELECT segment.ai_audio_job_id, analysis.id, segment.start_ms, item.ordinality, item.value->>'text',
        CASE WHEN times.timed THEN 'timed' WHEN times.start_ms IS NULL OR item.value->>'estimated' = 'true' THEN 'untimed' ELSE 'outside' END,
        'legacy',
        CASE WHEN times.timed THEN times.start_ms END,
        CASE WHEN times.timed AND times.end_ms >= times.start_ms AND times.end_ms <= segment.end_ms THEN times.end_ms END,
        CASE WHEN times.timed THEN times.start_ms ELSE segment.start_ms END,
        CASE WHEN times.timed AND times.end_ms >= times.start_ms AND times.end_ms <= segment.end_ms THEN times.end_ms
          WHEN times.timed THEN times.start_ms ELSE segment.end_ms END,
        segment.id, 'producer', now(), now()
      FROM ai_audio_analyses AS analysis
      JOIN ai_audio_segments AS segment ON segment.id = analysis.ai_audio_segment_id
      CROSS JOIN LATERAL jsonb_array_elements(analysis.transcription_segments) WITH ORDINALITY AS item(value, ordinality)
      CROSS JOIN LATERAL (SELECT
        CASE WHEN jsonb_typeof(item.value->'start') = 'number' AND (item.value->>'start')::numeric >= 0
          THEN segment.start_ms + round((item.value->>'start')::numeric * 1000)::bigint END AS start_ms,
        CASE WHEN jsonb_typeof(item.value->'end') = 'number' AND (item.value->>'end')::numeric >= 0
          THEN segment.start_ms + round((item.value->>'end')::numeric * 1000)::bigint END AS end_ms) AS raw
      CROSS JOIN LATERAL (SELECT raw.start_ms, raw.end_ms,
        coalesce(item.value->>'estimated', 'false') <> 'true' AND raw.start_ms BETWEEN segment.start_ms AND segment.end_ms AS timed) AS times
      WHERE analysis.transcription_state = 'succeeded' AND NOT analysis.timed_spans_complete
        AND jsonb_typeof(analysis.transcription_segments) = 'array' AND jsonb_typeof(item.value->'text') = 'string';
    SQL
  end

  # 旧 spans の行を語にする。時刻は出所の記録が無いので legacy。推定（estimated）の時刻は時刻として扱わず、
  # 素材の範囲を語のありうる範囲にする。補正のまとまりはそのまま引き継ぐ。
  def migrate_spans
    execute <<~SQL
      INSERT INTO ai_audio_transcript_words (ai_audio_job_id, ai_audio_analysis_id, origin_ms, position, text,
        timing, time_basis, start_ms, end_ms, bound_start_ms, bound_end_ms, ai_audio_segment_id, attribution,
        corrected_text, created_at, updated_at)
      SELECT segment.ai_audio_job_id, span.ai_audio_analysis_id, segment.start_ms, span.position, span.raw_text,
        CASE WHEN span.precision = 'estimated' THEN 'untimed' ELSE 'timed' END, 'legacy',
        CASE WHEN span.precision = 'estimated' THEN NULL ELSE span.start_ms END,
        CASE WHEN span.precision = 'estimated' THEN NULL ELSE span.end_ms END,
        CASE WHEN span.precision = 'estimated' THEN segment.start_ms ELSE span.start_ms END,
        CASE WHEN span.precision = 'estimated' THEN segment.end_ms ELSE span.end_ms END,
        segment.id, 'producer', span.corrected_text, span.created_at, span.updated_at
      FROM ai_audio_transcript_spans AS span
      JOIN ai_audio_analyses AS analysis ON analysis.id = span.ai_audio_analysis_id
      JOIN ai_audio_segments AS segment ON segment.id = analysis.ai_audio_segment_id
      WHERE NOT EXISTS (SELECT 1 FROM ai_audio_transcript_words AS word WHERE word.ai_audio_analysis_id = analysis.id);

      UPDATE ai_audio_transcript_words AS word SET group_leader_id = leader.id
      FROM ai_audio_transcript_spans AS span, ai_audio_transcript_words AS leader
      WHERE word.ai_audio_analysis_id = span.ai_audio_analysis_id AND word.position = span.position
        AND span.group_position IS NOT NULL AND word.text = span.raw_text
        AND leader.ai_audio_analysis_id = span.ai_audio_analysis_id AND leader.position = span.group_position;
    SQL
  end

  # 素材ごとの範囲で作られた未完了のバッチを、元音声の範囲に直す（素材の間の空白を除いて詰める）。
  # 完了済みで素材への保存を待っている結果は、語として保存する。
  def migrate_batches
    segments = {}
    select_rows(<<~SQL).each { |id, job_id, start_ms, naming| segments[id.to_i] = [ job_id.to_i, start_ms.to_i, naming == true || naming == "t" ] }
      SELECT segment.id, segment.ai_audio_job_id, segment.start_ms, job.processing_options->>'naming_only' = 'true'
      FROM ai_audio_segments AS segment JOIN ai_audio_jobs AS job ON job.id = segment.ai_audio_job_id
      WHERE segment.id IN (SELECT DISTINCT (part->>'segment_id')::bigint FROM ai_audio_transcription_batches AS batch,
        jsonb_array_elements(batch.parts) AS part WHERE part ? 'segment_id')
    SQL
    rows = select_rows("SELECT id, ai_audio_job_id, state, parts::text, results::text FROM ai_audio_transcription_batches WHERE parts->0 ? 'segment_id' ORDER BY id")
    now = Time.current
    rows.each do |id, job_id, state, parts_json, results_json|
      parts = JSON.parse(parts_json)
      # 元音声の上の範囲。命名のみの区間は元ファイルの中の位置、それ以外は素材ファイルの中の位置で記録されていた。
      sources = parts.map do |part|
        _job, start_ms, naming = segments.fetch(part.fetch("segment_id"))
        offset = naming ? 0 : start_ms
        [ part.fetch("source_start_ms") + offset, part.fetch("source_end_ms") + offset, part.fetch("segment_id") ]
      end
      merged = []
      sources.each do |start_ms, end_ms, _segment|
        if merged.any? && merged.last[1] == start_ms
          merged.last[1] = end_ms
        else
          merged << [ start_ms, end_ms ]
        end
      end
      cursor = 0
      converted = merged.map do |start_ms, end_ms|
        part = { start_ms: cursor, end_ms: cursor + end_ms - start_ms, source_start_ms: start_ms, source_end_ms: end_ms }
        cursor = part[:end_ms]
        part
      end
      segment_ids = sources.map(&:last).uniq
      results = results_json && JSON.parse(results_json)
      execute(<<~SQL)
        UPDATE ai_audio_transcription_batches SET parts = #{quote(converted.to_json)}::jsonb, duration_ms = #{cursor},
          segment_ids = '{#{segment_ids.join(",")}}', results = NULL WHERE id = #{id}
      SQL
      next unless state == "completed" && results.is_a?(Array)

      origin = converted.first.fetch(:source_start_ms)
      position = 0
      values = results.zip(sources).flat_map do |result, (part_start, part_end, segment_id)|
        Array(result["timestamps"]).filter_map do |item|
          text = item["text"]
          next unless text.is_a?(String)

          position += 1
          start_ms = part_start + (item.fetch("start") * 1000).round
          end_ms = part_start + (item.fetch("end") * 1000).round
          timed = item["estimated"] != true && start_ms >= part_start && end_ms >= start_ms && end_ms <= part_end
          bound = timed ? [ start_ms, end_ms ] : [ part_start, part_end ]
          "(#{job_id}, #{id}, #{origin}, #{position}, #{quote(text)}, #{quote(result["language"])}, " \
            "#{quote(timed ? "timed" : "untimed")}, 'legacy', #{timed ? start_ms : "NULL"}, #{timed ? end_ms : "NULL"}, " \
            "#{bound[0]}, #{bound[1]}, #{segment_id}, 'producer', #{quote(now)}, #{quote(now)})"
        end
      end
      next if values.empty?

      execute(<<~SQL)
        INSERT INTO ai_audio_transcript_words (ai_audio_job_id, ai_audio_transcription_batch_id, origin_ms, position, text, language,
          timing, time_basis, start_ms, end_ms, bound_start_ms, bound_end_ms, ai_audio_segment_id, attribution, created_at, updated_at)
        VALUES #{values.join(", ")}
      SQL
    end
  end
end
