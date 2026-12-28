module AiMaterials
  class InternalApi
    MAX_OUTPUT_BYTES = 128.megabytes
    MAX_ANALYSIS_RESULT_BYTES = 8.megabytes
    MAX_BULK_BYTES = 64.megabytes

    def call(env)
      request = Rack::Request.new(env)
      Rails.application.executor.wrap do
        dispatch(request)
      end
    rescue ActiveRecord::RecordNotFound
      respond(404, error: "not_found")
    rescue WorkerJobs::InvalidLease, WorkerJobs::NotAuthorized, AudioSource::Unsupported, AudioSource::TooLarge, BrowserVad::Invalid
      respond(409, error: "job_unavailable")
    rescue DriveItems::StorageQuota::Exceeded
      # ジョブは終了済み。リースが切れたときと同じ応答で、Go に作業をやめさせる。
      respond(409, error: "storage_limit_exceeded")
    rescue TranscriptExport::Invalid
      respond(404, error: "export_unavailable")
    rescue TranscriptExport::AuditFailed
      respond(503, error: "audit_unavailable")
    rescue CollectionReview::SourceChanged
      respond(410, error: "source_changed")
    rescue AnalysisWorker::InvalidLease, AnalysisWorker::Unavailable, CollectionReview::Unavailable, BatchTranscription::Unavailable
      respond(409, error: "analysis_unavailable")
    rescue UsageBudget::Limit => error
      # retry_at only when the allocation recovers; the worker then waits.
      respond(429, { error: "analysis_limit", retry_at: error.recovers_at&.utc&.iso8601 }.compact)
    rescue JSON::ParserError, Rack::BadRequest, WorkerJobs::InvalidOutput, AnalysisWorker::InvalidResult, CollectionReview::InvalidOutput, BatchTranscription::InvalidResult
      respond(422, error: "invalid_output")
    end

    private

    def dispatch(request)
      return respond(404, error: "not_found") unless request.post?

      if (export = %r{\A/internal/ai/v1/audio_exports/([0-9a-f]{64})/claim\z}.match(request.path_info))
        return respond(200, data: TranscriptExport.claim!(export[1]))
      end

      if (collection = %r{\A/internal/ai/v1/collections/([1-9][0-9]*)/(input|apply)\z}.match(request.path_info))
        review = CollectionReview.new
        token = request.get_header("HTTP_X_AI_LEASE")
        if collection[2] == "input"
          return respond(200, data: review.input(collection[1], token))
        end
        review.apply(collection[1], token)
        return respond(200, data: nil)
      end

      if request.path_info.start_with?("/internal/ai/v1/analyses/")
        return dispatch_analysis(request)
      end

      if request.path_info.start_with?("/internal/ai/v1/transcription_batches/")
        return dispatch_batch(request)
      end

      if request.path_info.start_with?("/internal/ai/v1/transcription_submissions/")
        return dispatch_submission(request)
      end

      if request.path_info.start_with?("/internal/ai/v1/audio_materials/")
        return dispatch_materials(request)
      end

      worker = WorkerJobs.new
      if request.path_info == "/internal/ai/v1/audio_jobs/claim"
        return respond(200, data: worker.claim)
      end

      path = %r{\A/internal/ai/v1/audio_jobs/([1-9][0-9]*)/(segments|complete|fail|generating)\z}.match(request.path_info)
      return respond(404, error: "not_found") unless path

      token = request.get_header("HTTP_X_AI_LEASE")
      case path[2]
      when "fail"
        worker.fail(job_id: path[1], token: token)
      when "generating"
        worker.mark_generating(job_id: path[1], token: token)
      else
        return respond(413, error: "invalid_content_length") unless (form = output_form(request))

        part = { job_id: path[1], token: token, intervals: JSON.parse(form.fetch("intervals", "")), files: form.fetch("files", []) }
        # 区間が候補で、ファイルを文字起こしの後に作ること（split_options の defer_materials への返事）。
        part[:deferred] = true if form["deferred"] == "true"
        # AI認識用の範囲（素材ごと）。送らない古い Go の区間は素材全体を送る。
        part[:recognition] = JSON.parse(form["recognition"]) if form.key?("recognition")
        # 区間を何回かに分けて送る Go は、公開済みの区間の数を offset で送る。
        offset = part_offset(form)

        if path[2] == "segments"
          worker.append(**part, offset: offset)
        else
          # 分割の計測値（元ファイルの長さ・前処理時間）。記録だけに使う。
          # まとめて送る文字起こしの要求（Go が元音声の時間軸で計画したもの）。
          batches = JSON.parse(form["transcription_batches"]) if form.key?("transcription_batches")
          worker.complete(**part, offset: offset, metrics: AudioMetrics.reported_split(form["metrics"]), transcription_batches: batches)
        end
      end
      respond(200, data: nil)
    end

    # 文字起こしの後の、素材の確定と生成（MaterialFinalization）。知らない Go が取り違えないよう、分割とは別の入口にする。
    def dispatch_materials(request)
      worker = MaterialFinalization.new
      return respond(200, data: worker.claim) if request.path_info == "/internal/ai/v1/audio_materials/claim"

      path = %r{\A/internal/ai/v1/audio_materials/([1-9][0-9]*)/(boundaries|segments|complete|fail)\z}.match(request.path_info)
      return respond(404, error: "not_found") unless path

      job = { job_id: path[1], token: request.get_header("HTTP_X_AI_LEASE") }
      case path[2]
      when "fail" then worker.fail(**job)
      when "boundaries"
        length = Integer(request.content_length, exception: false)
        return respond(413, error: "invalid_content_length") unless length&.between?(1, MAX_ANALYSIS_RESULT_BYTES)

        return respond(200, data: worker.decide(**job, payload: JSON.parse(request.body.read(MAX_ANALYSIS_RESULT_BYTES + 1))))
      else
        return respond(413, error: "invalid_content_length") unless (form = output_form(request))

        part = { **job, intervals: JSON.parse(form.fetch("intervals", "")), files: form.fetch("files", []), offset: part_offset(form) }
        path[2] == "segments" ? worker.append(**part) : worker.complete(**part, metrics: AudioMetrics.reported_split(form["metrics"]))
      end
      respond(200, data: nil)
    end

    # ファイルを含む multipart。大きすぎるものは読まない。
    def output_form(request)
      request.POST if Integer(request.content_length, exception: false)&.between?(1, MAX_OUTPUT_BYTES)
    end

    def part_offset(form)
      return unless form.key?("offset")

      Integer(form["offset"], exception: false) || raise(WorkerJobs::InvalidOutput)
    end

    def dispatch_batch(request)
      worker = BatchTranscription.new
      return respond(200, data: worker.claim) if request.path_info == "/internal/ai/v1/transcription_batches/claim"

      bulk = %r{\A/internal/ai/v1/transcription_batches/(lease|lease_groups|permit|report|requests)\z}.match(request.path_info)
      if bulk
        body = bulk_body(request)
        data = case bulk[1]
        when "lease" then worker.lease(limit: body["limit"], per_owner: body["per_owner"], order: body.fetch("order", "fair"))
        when "lease_groups" then worker.lease_groups(limit: body["limit"])
        when "permit" then worker.permit_all(body["batches"])
        when "requests" then worker.record_request(body)
        else worker.report_all(body["reports"])
        end
        return respond(200, data: data)
      end

      path = %r{\A/internal/ai/v1/transcription_batches/([1-9][0-9]*)/(permit|complete|fail)\z}.match(request.path_info)
      return respond(404, error: "not_found") unless path

      token = request.get_header("HTTP_X_AI_LEASE")
      if path[2] == "permit"
        worker.permit(path[1], token)
      else
        length = Integer(request.content_length, exception: false)
        return respond(413, error: "invalid_content_length") unless length&.between?(1, MAX_ANALYSIS_RESULT_BYTES)

        body = JSON.parse(request.body.read(MAX_ANALYSIS_RESULT_BYTES + 1))
        raise BatchTranscription::InvalidResult unless body.is_a?(Hash)

        path[2] == "complete" ? worker.complete(path[1], token, body) : worker.fail(path[1], token, body)
      end
      respond(200, data: nil)
    end

    # 一括処理の計画。Go は計画できる submission を1つ読み、要求の組を返す。
    def dispatch_submission(request)
      worker = SubmissionPlan.new
      return respond(200, data: worker.claim) if request.path_info == "/internal/ai/v1/transcription_submissions/claim"

      path = %r{\A/internal/ai/v1/transcription_submissions/([1-9][0-9]*)/plan\z}.match(request.path_info)
      return respond(404, error: "not_found") unless path

      worker.save(path[1], bulk_body(request))
      respond(200, data: nil)
    end

    # Bulk calls carry results of up to BatchTranscription::MAX_LEASE batches.
    def bulk_body(request)
      length = Integer(request.content_length, exception: false)
      raise BatchTranscription::InvalidResult unless length&.between?(2, MAX_BULK_BYTES)

      body = JSON.parse(request.body.read(MAX_BULK_BYTES + 1))
      raise BatchTranscription::InvalidResult unless body.is_a?(Hash)

      body
    end

    def dispatch_analysis(request)
      worker = AnalysisWorker.new
      return respond(200, data: worker.claim) if request.path_info == "/internal/ai/v1/analyses/claim"

      path = %r{\A/internal/ai/v1/analyses/([1-9][0-9]*)/(permit|complete|fail)\z}.match(request.path_info)
      return respond(404, error: "not_found") unless path

      token = request.get_header("HTTP_X_AI_LEASE")
      if path[2] == "permit"
        worker.permit(id: path[1], token: token)
      else
        length = Integer(request.content_length, exception: false)
        return respond(413, error: "invalid_content_length") unless length&.between?(1, MAX_ANALYSIS_RESULT_BYTES)

        body = JSON.parse(request.body.read(MAX_ANALYSIS_RESULT_BYTES + 1))
        raise AnalysisWorker::InvalidResult unless body.is_a?(Hash)

        if path[2] == "complete"
          worker.complete(id: path[1], token: token, result: body)
        else
          worker.fail(id: path[1], token: token, dispatched: body["dispatched"], failure: body["failure"])
        end
      end
      respond(200, data: nil)
    end

    def respond(status, data)
      [ status, { "content-type" => "application/json", "cache-control" => "no-store" }, [ JSON.generate(data) ] ]
    end
  end
end
