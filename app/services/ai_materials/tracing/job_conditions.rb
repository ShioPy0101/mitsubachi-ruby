module AiMaterials
  module Tracing
    # ジョブを始めたときの条件を、利用者の指定・組織とシステムの設定・実際に使われたものに分けて返す。
    #
    # どれもジョブの開始時に保存された値だけを使う。いまのポリシーや共通設定は後から変わるので、保存が無い項目を
    # それで補わない（recorded: false や nil のまま返す）。
    class JobConditions
      # 利用者が開始時に指定できる項目（ProcessingOptions.for_run が受け付けるもの）。
      REQUEST_KEYS = %w[scope mode model folder_mode naming_only keep_names routing].freeze
      SPLIT_KEYS = %w[detection noise_db minimum_silence_ms padding_ms bitrate_kbps].freeze

      def initialize(job)
        @job = job
        @options = job.processing_options
        @submission = job.ai_audio_submission
      end

      def to_h
        { requested: requested, system: system, executed: executed }
      end

      # 利用者の指定。source は値の出どころ。
      #   recorded     … 開始時のリクエストをそのまま保存した値
      #   job_snapshot … 保存を始める前のジョブで、処理条件の写し（processing_options）に残る指定。写しは組織の設定と
      #                  合わせた後の値なので、指定の範囲（scope）のように元の値が残らない項目は返さない
      #   none         … どちらも無い
      def requested
        saved = @submission&.requested_settings
        base = { processing_mode: @submission&.processing_mode, destination_id: @job.destination_id }
        if saved
          settings = saved["settings"]
          return base.merge(source: "recorded", settings_given: settings.is_a?(Hash), destination_id: saved["destination_id"],
            organize: saved["organize"], browser_vad_supplied: saved["browser_vad_supplied"], start_paused: saved["start_paused"],
            settings: settings.is_a?(Hash) ? settings.slice(*REQUEST_KEYS) : nil)
        end
        given = @options&.slice(*REQUEST_KEYS)
        return base.merge(source: "none", settings_given: nil, settings: nil) if given.blank?

        # 有効なときだけ書かれる項目は、ほかの指定が残っているジョブで無ければ、指定しなかったことを表す。
        base.merge(source: "job_snapshot", settings_given: true,
          settings: { "naming_only" => false, "keep_names" => false }.merge(given))
      end

      # 組織のポリシーと共通設定から、開始時に決まった値。
      def system
        {
          recorded: !@options.nil?,
          policy: @submission&.policy_snapshot,
          transcription: @options&.fetch("transcription", nil),
          transcription_provider: (@job.cloud_transcription_provider if @options&.fetch("transcription", nil) == "cloud"),
          text_correction: @options&.fetch("gemini", nil),
          # この2つは有効なときだけ書かれる（AiUsagePolicy#processing_options）。
          proper_noun_correction: @options && @options["proper_noun_correction"] == true,
          auto_tagging: @options && @options["auto_tagging"] == true,
          collection_pipeline: @options&.fetch("collection_pipeline", nil),
          audio_split: @options&.slice(*SPLIT_KEYS),
          split_limits: @job.split_limits,
          batch_request: (@submission.attributes.slice("request_max_audio_ms", "request_max_recordings", "preparation_timeout_ms") if @submission&.processing_mode == "batch"),
          refund_on_failure: @submission&.refund_on_failure
        }
      end

      # 実際に使われたモデル。結果に記録されたものだけ。
      def executed
        analyses = AiAudioAnalysis.joins(:ai_audio_segment).where(ai_audio_segments: { ai_audio_job_id: @job.id })
        stages = AiAuditEvent.where(audio_job_id: @job.id, operation: "collection_review", event: "stage_saved").where("details ? 'model'")
          .distinct.pluck(Arel.sql("details ->> 'stage'"), Arel.sql("details ->> 'model'"))
        decisions, texts = stages.partition { |stage, _model| stage == CollectionReviewBoard::STATION_STAGE }
        {
          transcription_methods: analyses.where.not(transcription_method: nil).distinct.pluck(:transcription_method).sort,
          # まとめて送った素材は、複数の要求のモデルを「,」でつないで持つ。
          transcription_models: analyses.where.not(transcription_model: nil).distinct.pluck(:transcription_model).flat_map { |model| model.split(",") }.uniq.sort,
          text_models: (texts.map(&:last) + analyses.where.not(summary_model: nil).distinct.pluck(:summary_model)).uniq.sort,
          decision_models: decisions.map(&:last).uniq.sort
        }
      end
    end
  end
end
