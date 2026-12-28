module AiMaterials
  module Tracing
    # 外部AIへの実際の呼び出しを1回1行にした一覧（システム管理者用）。
    #
    # 専用の表は持たず、既にある記録から組み立てる。1行は「提供元への HTTP 呼び出し1回」で、複数の録音をまとめた
    # 要求も1行になる。Mitsubachi がまとめて送る判断（dispatch）や、Gateway が送らずに断ったもの（利用枠など）は
    # 呼び出しではないので含めない。後者は処理履歴の経過に出る。
    #
    #   request … ai_audio_transcription_requests。HTTP 2xx を得た一括文字起こし（key は t<id>）
    #   post    … provider_posts を残した監査イベント。文章補正・意思決定・要約（key は p<event>.<何番目か>）
    #   event   … 上のどちらにも残っていない呼び出し。2xx を得なかった文字起こしと、POST を記録する前の補正（key は e<event>）
    #   chunk   … 区間ごとの文字起こし（Whisper）。1つの完了イベントに要求IDが並ぶ（key は c<event>.<何番目か>）
    #
    # 一覧と検索では、送信本文と生の応答（数MBになり得る）を読まない。監査イベントは本文を除いた生成列
    # （provider_calls・outline）だけを、文字起こしの要求は exchange だけを読む。
    class RequestIndex
      class Invalid < StandardError; end

      # undetermined … 応答は届いたが、採用できるかの判定が残っていないもの
      VERDICTS = %w[answered unusable provider_error no_answer undetermined].freeze
      OPERATIONS = %w[transcription summary collection_review material_boundary].freeze
      STAGES = %w[text station_names].freeze
      KEY = /\A(?:t(?<request>[1-9][0-9]{0,18})|(?<kind>[pce])(?<event>[1-9][0-9]{0,18})(?:\.(?<index>[0-9]{1,3}))?)\z/
      UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/
      MAX_ID = 9_223_372_036_854_775_807

      # 提供元が答えた（または答えなかった）ことを示す失敗だけを呼び出しとして数える。
      PROVIDERS = "('gemini', 'workers_ai')"

      # 1つの Gateway リクエストが複数回呼び出すことがある。呼び出しごとの結果（verdict など）があればそれだけを使う。
      # 結果を残す前の記録では、Gateway リクエスト全体の失敗理由は最後の呼び出しのものとし、それより前の呼び出しには
      # 付けない。前の呼び出しの 2xx が採用されたかは分からないので undetermined とする。
      POST_STATUS = "(call.post ->> 'status')::int"
      LAST_POST = "call.position = jsonb_array_length(event.provider_calls)"
      # Gateway が提供元の失敗として返した理由。Mitsubachi が結果を拒んだ理由（save_failed など）は含めない。
      POST_FAILURE = "COALESCE(refusal.failure_code, CASE WHEN event.outline ->> 'failure_source' IN #{PROVIDERS} THEN event.outline ->> 'failure_code' END)"

      # %{requests}・%{events} には、絞り込みのうち元の表の索引で引けるものが入る（#narrow）。外側の条件だけでは、
      # DISTINCT ON や配列の展開をすべて終えてから絞ることになり、ジョブ1件の検索でも全イベントを読んでしまう。
      CALLS_SQL = <<~SQL.freeze
        SELECT 't' || request.id AS key, 'request' AS source, request.id AS source_id, 0 AS call_index,
          'transcription' AS operation, NULL::text AS stage, request.organization_id, NULL::bigint AS audio_job_id,
          request.created_at AS occurred_at, request.gateway_request_id, request.model,
          request.exchange ->> 'provider_request_id' AS provider_request_id,
          request.exchange ->> 'sent_at' AS sent_at, request.exchange ->> 'responded_at' AS responded_at,
          (request.exchange ->> 'provider_status')::int AS provider_status, request.exchange ->> 'provider_state' AS provider_state,
          request.outcome::text AS verdict, request.exchange ->> 'failure_code' AS failure_code,
          request.batch_ids, request.exchange AS facts, 1 AS call_count
        FROM ai_audio_transcription_requests AS request
        WHERE %{requests}
        UNION ALL
        SELECT 'p' || event.id || '.' || (call.position - 1), 'post', event.id, (call.position - 1)::int,
          event.operation, event.outline ->> 'stage', event.organization_id, event.audio_job_id,
          event.created_at, COALESCE(call.post ->> 'gateway_request_id', event.gateway_request_id),
          COALESCE(substring(call.post ->> 'destination' FROM '/models/([^/:]+)'), saved.model),
          call.post ->> 'provider_request_id', call.post ->> 'sent_at', call.post ->> 'responded_at',
          #{POST_STATUS},
          COALESCE(call.post ->> 'provider_state', CASE WHEN #{LAST_POST} AND #{POST_STATUS} BETWEEN 200 AND 299 THEN refusal.provider_state END),
          CASE
            WHEN call.post ->> 'verdict' IN (#{VERDICTS.map { |verdict| "'#{verdict}'" }.join(", ")}) THEN call.post ->> 'verdict'
            WHEN call.post ->> 'status' IS NULL THEN 'no_answer'
            WHEN #{POST_STATUS} NOT BETWEEN 200 AND 299 THEN 'provider_error'
            WHEN NOT (#{LAST_POST}) THEN 'undetermined'
            WHEN #{POST_FAILURE} IS NOT NULL THEN 'unusable'
            ELSE 'answered'
          END,
          CASE WHEN call.post ? 'verdict' THEN call.post ->> 'failure_code' WHEN #{LAST_POST} THEN #{POST_FAILURE} END, NULL::bigint[],
          call.post, jsonb_array_length(event.provider_calls)
        FROM ai_audit_events AS event
        CROSS JOIN LATERAL jsonb_array_elements(event.provider_calls) WITH ORDINALITY AS call(post, position)
        LEFT JOIN LATERAL (
          SELECT COALESCE(kept.outline, kept.details) ->> 'failure_code' AS failure_code,
            COALESCE(kept.outline, kept.details) ->> 'provider_state' AS provider_state FROM ai_audit_events AS kept
          WHERE kept.gateway_request_id = event.gateway_request_id AND kept.event = 'provider_response' ORDER BY kept.id LIMIT 1
        ) AS refusal ON true
        LEFT JOIN LATERAL (
          SELECT kept.details ->> 'model' AS model FROM ai_audit_events AS kept
          WHERE kept.gateway_request_id = event.gateway_request_id AND kept.event = 'stage_saved' AND kept.details ? 'model' ORDER BY kept.id LIMIT 1
        ) AS saved ON true
        WHERE event.provider_calls IS NOT NULL AND %{events}
        UNION ALL
        SELECT * FROM (
          SELECT DISTINCT ON (event.gateway_request_id) 'e' || event.id, 'event', event.id, 0,
            event.operation, event.details ->> 'stage', event.organization_id, event.audio_job_id,
            event.created_at, event.gateway_request_id, event.details ->> 'model', event.details ->> 'provider_request_id',
            event.details ->> 'sent_at', event.details ->> 'responded_at', (event.details ->> 'provider_status')::int, event.details ->> 'provider_state',
            CASE
              WHEN event.event IN ('completed', 'stage_saved') THEN 'answered'
              WHEN event.details ->> 'provider_status' IS NULL THEN 'no_answer'
              WHEN (event.details ->> 'provider_status')::int BETWEEN 200 AND 299 THEN 'unusable'
              ELSE 'provider_error'
            END,
            event.details ->> 'failure_code', NULL::bigint[], NULL::jsonb, 1
          FROM ai_audit_events AS event
          WHERE event.gateway_request_id IS NOT NULL AND event.provider_calls IS NULL AND %{events}
            AND event.operation IN ('transcription', 'summary', 'collection_review')
            AND (event.event IN ('completed', 'stage_saved')
              OR (event.event IN ('failed', 'retry_scheduled', 'quota_wait', 'quota_waiting', 'usage_rejected') AND event.details ->> 'failure_source' IN #{PROVIDERS}))
            AND NOT EXISTS (SELECT 1 FROM ai_audio_transcription_requests AS covered WHERE covered.gateway_request_id = event.gateway_request_id)
            AND NOT EXISTS (SELECT 1 FROM ai_audit_events AS covered
              WHERE covered.gateway_request_id = event.gateway_request_id AND covered.provider_calls IS NOT NULL)
          ORDER BY event.gateway_request_id, event.id
        ) AS uncovered
        UNION ALL
        SELECT 'c' || event.id || '.' || (chunk.position - 1), 'chunk', event.id, (chunk.position - 1)::int,
          event.operation, NULL, event.organization_id, event.audio_job_id,
          event.created_at, chunk.id, event.details ->> 'model', NULL, NULL, NULL, NULL, NULL, 'answered', NULL, NULL::bigint[], NULL::jsonb, 1
        FROM ai_audit_events AS event
        CROSS JOIN LATERAL jsonb_array_elements_text(event.details -> 'gateway_request_ids') WITH ORDINALITY AS chunk(id, position)
        WHERE event.operation = 'transcription' AND event.event = 'completed' AND event.provider_calls IS NULL
          AND jsonb_typeof(event.details -> 'gateway_request_ids') = 'array' AND %{events}
      SQL
      private_constant :CALLS_SQL

      # @param filters [Hash] request_id・gateway_request_id・audio_job_id・batch_id・submission_id・organization_id・
      #   source_name・operation・stage・model・verdict・from・to。空の値は条件にしない
      # @raise [Invalid] 形の合わない値。黙って無視すると、絞り込んだつもりの一覧に関係のない行が並ぶため
      def initialize(filters = {})
        @filters = filters.to_h.symbolize_keys.transform_values(&:presence).compact
      end

      # @return [Array(Array<Hash>, Integer)] その頁の行と、条件に合う全件数
      def page(number:, per_page:)
        where, binds = conditions
        total = without_jit { connection.select_value("SELECT count(*) FROM (#{calls_sql}) AS calls #{where}", "AI request count", binds).to_i }
        rows = select(where, binds, "ORDER BY occurred_at DESC, source_id DESC, call_index DESC LIMIT #{Integer(per_page)} OFFSET #{(Integer(number) - 1) * Integer(per_page)}")
        [ rows, total ]
      end

      # @return [Hash, nil] key の指す呼び出し
      def self.find(key)
        return unless key.to_s.match?(KEY)

        new(request_id: key.to_s).send(:first_row)
      end

      # ジョブに関わる呼び出し。ほかの録音とまとめて送ったものも含む。古い順。
      def self.for_job(job_id, limit: 200)
        index = new(audio_job_id: job_id.to_s)
        where, binds = index.send(:conditions)
        index.send(:select, where, binds, "ORDER BY occurred_at, source_id, call_index LIMIT #{Integer(limit)}")
      end

      private

      def connection
        ApplicationRecord.connection
      end

      # 配列の展開と相関した副問い合わせの行数を、PostgreSQL は実際よりずっと多く見積もる。そのままでは数件の
      # 検索でも JIT のコンパイルが走り、それだけで1秒近くかかる。このクエリの間だけ止める。
      def without_jit
        ApplicationRecord.transaction do
          connection.execute("SET LOCAL jit = off")
          yield
        end
      end

      def first_row
        where, binds = conditions
        select(where, binds, "LIMIT 1").first
      end

      def select(where, binds, order)
        result = without_jit { connection.select_all("SELECT * FROM (#{calls_sql}) AS calls #{where} #{order}", "AI requests", binds) }
        result.map { |row| result.columns.to_h { |column| [ column, result.column_types[column]&.deserialize(row[column]) || row[column] ] } }
      end

      # 元の表に直接かける条件。
      def calls_sql
        format(CALLS_SQL, requests: @requests.join(" AND ").presence || "true", events: @events.join(" AND ").presence || "true")
      end

      def conditions
        @clauses = []
        @binds = []
        @requests = []
        @events = []
        filter_key
        if @filters[:gateway_request_id]
          exact("gateway_request_id", uuid(:gateway_request_id))
          # Whisper の完了イベントは複数の要求IDを配列で持ち、生成列には出ない。
          @requests << "request.gateway_request_id = $#{@binds.size}"
          @events << "(event.gateway_request_id = $#{@binds.size} OR event.details -> 'gateway_request_ids' ? $#{@binds.size})"
        end
        if @filters[:organization_id]
          exact("organization_id", id(:organization_id))
          @requests << "request.organization_id = $#{@binds.size}"
          @events << "event.organization_id = $#{@binds.size}"
        end
        exact("operation", choice(:operation, OPERATIONS)) if @filters[:operation]
        exact("stage", choice(:stage, STAGES)) if @filters[:stage]
        exact("verdict", choice(:verdict, VERDICTS)) if @filters[:verdict]
        exact("model", @filters[:model].to_s) if @filters[:model]
        if @filters[:from]
          from = bind(time(:from))
          @clauses << "occurred_at >= #{from}"
          # 1回の呼び出しの複数のイベントは続けて書かれる。代表に選ぶ最初の1件を落とさないよう、1日の余裕を取って先に絞る。
          @events << "event.created_at >= #{from}::timestamp - interval '1 day'"
        end
        @clauses << "occurred_at < #{bind(time(:to))}" if @filters[:to]
        if @filters[:batch_id]
          job_ids = AiAudioTranscriptionBatch.where(id: id(:batch_id)).pluck(:ai_audio_job_id)
          gateways = AiAuditEvent.where(audio_job_id: job_ids).where("details ->> 'batch_id' = ?", @filters[:batch_id].to_s)
          carrying(jobs: [], batches: [ id(:batch_id) ], gateways: gateways)
        end
        in_jobs([ id(:audio_job_id) ]) if @filters[:audio_job_id]
        in_jobs(AiAudioJob.where(submission_id: uuid(:submission_id)).ids) if @filters[:submission_id]
        if @filters[:source_name]
          in_jobs(AiAudioJob.joins(:source).where("drive_items.name ILIKE ?", "%#{ApplicationRecord.sanitize_sql_like(@filters[:source_name].to_s)}%").ids)
        end
        [ @clauses.any? ? "WHERE #{@clauses.join(' AND ')}" : "", @binds ]
      end

      # 数字だけの値は、文字起こしリクエストの ID（監査や本番調査で使ってきた番号）として扱う。
      def filter_key
        return unless (value = @filters[:request_id])

        value = "t#{value}" if value.to_s.match?(/\A[1-9][0-9]*\z/)
        match = KEY.match(value.to_s) or raise Invalid
        source_id = (match[:request] || match[:event]).to_i
        raise Invalid if source_id > MAX_ID

        # source_id でも絞り、元の表の索引を使えるようにする。
        exact("source_id", source_id)
        exact("key", value.to_s)
      end

      # 指定したジョブの録音を運んだ呼び出し。まとめて送った文章補正の POST は最初のジョブにだけ記録されるので、
      # ジョブ自身のイベントに残る Gateway の要求IDからもたどる。
      def in_jobs(job_ids)
        carrying(jobs: job_ids, batches: AiAudioTranscriptionBatch.where(ai_audio_job_id: job_ids).ids, gateways: AiAuditEvent.where(audio_job_id: job_ids))
      end

      def carrying(jobs:, batches:, gateways:)
        jobs = bind("{#{jobs.join(',')}}")
        batches = bind("{#{batches.join(',')}}")
        gateways = bind(PG::TextEncoder::Array.new.encode(gateways.where.not(gateway_request_id: nil).distinct.pluck(:gateway_request_id)))
        @requests << "(request.batch_ids && #{batches}::bigint[] OR request.gateway_request_id = ANY(#{gateways}::text[]))"
        @events << "(event.audio_job_id = ANY(#{jobs}::bigint[]) OR event.gateway_request_id = ANY(#{gateways}::text[]))"
      end

      def exact(column, value)
        @clauses << "#{column} = #{bind(value)}"
      end

      def bind(value)
        @binds << value
        "$#{@binds.size}"
      end

      def id(name)
        value = Integer(@filters[name].to_s, 10, exception: false)
        raise Invalid unless value&.between?(1, MAX_ID)

        value
      end

      def uuid(name)
        @filters[name].to_s.match?(UUID) ? @filters[name].to_s.downcase : raise(Invalid)
      end

      def choice(name, values)
        values.include?(@filters[name]) ? @filters[name] : raise(Invalid)
      end

      def time(name)
        Time.iso8601(@filters[name].to_s).utc.strftime("%F %T.%6N")
      rescue ArgumentError
        raise Invalid
      end
    end
  end
end
