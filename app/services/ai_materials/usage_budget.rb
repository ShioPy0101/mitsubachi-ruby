module AiMaterials
  class UsageBudget
    # テナントの利用量の上限の判定・予約・受付を行う。1回の処理の量の計算は UsageMeasure、
    # 数える行の決まりは AiAudioAnalysisUsage.counted にある。提供元の利用枠は Gateway が管理する。
    ACCOUNTED_STATES = AiAudioAnalysisUsage::ACCOUNTED_STATES
    TRANSCRIPTION_MODEL = UsageMeasure::WHISPER_MODEL
    # 組織ごとの advisory lock の1つ目の鍵（2つ目は組織 ID）。
    LOCK_NAMESPACE = 1_734_026_881
    # 音声時間はWeb APIのJSONで正確に扱える整数、回数はPostgreSQLのintegerの範囲に収める。
    MAXIMUMS = {
      "cloud_audio_daily_ms" => (2**53 - 1), "cloud_audio_monthly_ms" => (2**53 - 1),
      "summary_daily_requests" => (2**31 - 1), "summary_monthly_requests" => (2**31 - 1),
      "batch_daily_submission_limit" => (2**31 - 1)
    }.freeze

    # The organization's allocation for a period is used up. When the
    # request fits in an allocation that is not zero, it recovers when the
    # period ends (UTC, as counted): the work waits instead of failing. A
    # zero allocation (switched off by an administrator) or a request larger
    # than the whole allocation never recovers.
    class Limit < StandardError
      attr_reader :details, :recovers_at

      def initialize(scope:, period:, attribute:, maximum:, used:, requested:, recovers_at: nil)
        super("analysis_limit")
        @recovers_at = recovers_at
        @details = {
          limit_scope: scope, limit_period: period, limit_unit: attribute,
          limit_maximum: maximum, limit_used: used, limit_requested: requested
        }
        @details[:limit_recovers_at] = recovers_at.utc.iso8601 if recovers_at
      end

      def recoverable?
        !recovers_at.nil?
      end
    end

    PERIOD_ENDS = {
      daily: ->(now) { now.beginning_of_day + 1.day },
      monthly: ->(now) { now.beginning_of_month.next_month }
    }.freeze
    class InvalidLimit < StandardError; end

    def self.settings_input(raw)
      return {} if raw.nil?
      settings = raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
      raise InvalidLimit unless settings.is_a?(Hash)

      settings = settings.stringify_keys
      unless settings.all? { |key, value| MAXIMUMS.key?(key) &&
          (value.nil? || (value.is_a?(Integer) && value.between?(0, MAXIMUMS.fetch(key)))) }
        raise InvalidLimit
      end
      settings
    end

    # 組織の上限は AI利用ポリシーが決める。利用量制限が無効なポリシーでは、利用実績は
    # 記録するが、判定のための集計と全体のロックを省く（拒否しない）。値が nil の期間は上限なし。
    def self.enforced_limits(organization)
      organization.ai_usage_policy.enforced_limits
    end

    # 同じ素材・同じ処理の予約が残っていれば、それを返す（二重に予約しない）。
    def reserve!(analysis, operation)
      existing = analysis.ai_audio_analysis_usages.find_by(operation: operation, state: "reserved")
      return existing if existing

      charge = estimate(analysis, operation)
      check_limits!(analysis, operation, charge, Time.current.utc)
      job = analysis.ai_audio_segment.ai_audio_job
      analysis.ai_audio_analysis_usages.create!(
        **charge, operation: operation, state: "reserved",
        organization: job.organization, organization_membership: job.organization_membership
      )
    end

    # Callers hold the analysis lock. Later chunks keep the period of the
    # first admission even if a single logical attempt crosses midnight.
    def admit!(usage)
      return if usage.admitted_at?

      now = Time.current.utc
      if usage.created_at.utc.to_date != now.to_date
        charge = usage.attributes.symbolize_keys
        check_limits!(usage.ai_audio_analysis, usage.operation, charge, now, exclude_id: usage.id)
      end
      usage.update!(admitted_at: now)
    end

    # Admits several groups of analyses under one accounting lock, reading
    # each organization's use once. A group (the analyses one request needs)
    # is admitted whole or refused whole. Analyses without a reservation get
    # one; reservations not yet admitted are admitted. Returns the refusals
    # by group key. Each group: { key:, job:, analyses:, reserved: }.
    def admit_groups!(groups, operation)
      return {} if groups.empty?

      now = Time.current.utc
      attribute = operation == "transcription" ? :audio_ms : :request_count
      prefix, suffix = operation == "transcription" ? [ "cloud_audio", "ms" ] : [ "summary", "requests" ]
      refusals = {}
      created = []
      admitted = []
      by_organization = groups.group_by { |group| group.fetch(:job).organization_id }.values
      limits_by_organization = by_organization.to_h do |list|
        [ list.first.fetch(:job).organization_id, self.class.enforced_limits(list.first.fetch(:job).organization) ]
      end
      # 上限のある組織だけを、組織ごとの鍵で順に排他する。無制限の組織は集計も排他もしない。
      lock_accounting!(limits_by_organization.select { |_, limits| limits }.keys)
      by_organization.each do |list|
        organization = list.first.fetch(:job).organization
        limits = limits_by_organization.fetch(organization.id)
        periods = { daily: now.beginning_of_day, monthly: now.beginning_of_month }
        used = AiAudioAnalysisUsage.period_totals(organization.id, operation, attribute, periods) if limits
        list.each do |group|
          reserved = group.fetch(:reserved).reject(&:admitted_at?)
          reserved_ids = group.fetch(:reserved).map(&:ai_audio_analysis_id)
          charges = group.fetch(:analyses).reject { |analysis| reserved_ids.include?(analysis.id) }
            .map { |analysis| [ analysis, estimate(analysis, operation) ] }
          # A reservation from an earlier day counts again in the period it is admitted.
          requested = charges.sum { |_, charge| charge.fetch(attribute) } +
            reserved.sum { |usage| usage.created_at.utc.to_date == now.to_date ? 0 : usage.public_send(attribute) }
          if limits
            limit = refusal(used, periods.keys.index_with { |key| limits.fetch("#{prefix}_#{key}_#{suffix}") }, requested, attribute, now)
            if limit
              refusals[group.fetch(:key)] = limit
              next
            end

            used.transform_values! { |value| value + requested }
          end
          job = group.fetch(:job)
          charges.each do |analysis, charge|
            created << charge.merge(ai_audio_analysis_id: analysis.id, operation: operation, state: "reserved",
              organization_id: job.organization_id, organization_membership_id: job.organization_membership_id,
              admitted_at: now, created_at: now, updated_at: now)
          end
          admitted.concat(reserved.map(&:id))
        end
      end
      AiAudioAnalysisUsage.insert_all!(created) if created.any?
      AiAudioAnalysisUsage.where(id: admitted).update_all(admitted_at: now, updated_at: now) if admitted.any?
      refusals
    end

    private

    # 組織ごとの鍵で排他する（別の組織の受付を待たせない）。複数の組織は ID の順に取り、
    # 互いに待ち合わないようにする。鍵は呼び出し側のトランザクションの終わりまで保たれる。
    def lock_accounting!(organization_ids)
      connection = AiAudioAnalysisUsage.connection
      organization_ids.uniq.sort.each do |id|
        connection.execute(
          AiAudioAnalysisUsage.sanitize_sql_array([ "SELECT pg_advisory_xact_lock(?, ?)", LOCK_NAMESPACE, id % (2**31) ])
        )
      end
    end

    def check_limits!(analysis, operation, charge, now, exclude_id: nil)
      job = analysis.ai_audio_segment.ai_audio_job
      organization_limits = self.class.enforced_limits(job.organization)
      return unless organization_limits

      lock_accounting!([ job.organization_id ])
      # 組織ごとの配分だけを確認する。外部APIの利用枠（Workers AIのNeuron、GeminiのRPM・RPDなど）は
      # Gatewayが送信直前に確保し、金額による上限は持たない。
      attribute = operation == "transcription" ? :audio_ms : :request_count
      prefix, suffix = operation == "transcription" ? [ "cloud_audio", "ms" ] : [ "summary", "requests" ]
      periods = { daily: now.beginning_of_day, monthly: now.beginning_of_month }
      used = AiAudioAnalysisUsage.period_totals(job.organization_id, operation, attribute, periods)
      # 受付し直す予約は、まだ前の日の期間に数えられている。今の期間からは除いて数え直す。
      if exclude_id
        excluded = AiAudioAnalysisUsage.counted.where(id: exclude_id)
        used = used.to_h { |period, value| [ period, value - excluded.accounted_since(periods.fetch(period)).sum(attribute) ] }
      end
      limits = periods.keys.index_with { |period| organization_limits.fetch("#{prefix}_#{period}_#{suffix}") }
      limit = refusal(used, limits, charge.fetch(attribute), attribute, now)
      raise limit if limit
    end

    # The refusal for a request, or nil when every period has room. It names
    # the first period that refuses and recovers when every refusing period
    # has ended, unless one of them can never admit the request.
    def refusal(used, limits, requested, attribute, now)
      refusing = limits.keys.select { |period| limits.fetch(period) && used.fetch(period) + requested > limits.fetch(period) }
      return if refusing.empty?

      recoverable = refusing.all? { |period| limits.fetch(period).positive? && requested <= limits.fetch(period) }
      period = refusing.first
      Limit.new(scope: :organization, period: period, attribute: attribute, maximum: limits.fetch(period),
        used: used.fetch(period), requested: requested,
        recovers_at: (refusing.map { |key| PERIOD_ENDS.fetch(key).call(now) }.max if recoverable))
    end

    # 方式はジョブ作成時のスナップショット（ポリシーを変えても、作成済みのジョブの数え方は変わらない）。
    def estimate(analysis, operation)
      return UsageMeasure.summary_item unless operation == "transcription"

      segment = analysis.ai_audio_segment
      # クラウドの文字起こしは、どちらの方式も AI認識用の範囲だけを送る。
      if segment.ai_audio_job.batch_transcription?
        UsageMeasure.gemini_batch(RecognitionRanges.duration_ms(segment))
      else
        UsageMeasure.whisper(RecognitionRanges.duration_ms(segment))
      end
    end
  end
end
