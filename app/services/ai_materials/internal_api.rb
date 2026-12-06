module AiMaterials
  class InternalApi
    MAX_OUTPUT_BYTES = 128.megabytes

    def call(env)
      request = Rack::Request.new(env)
      Rails.application.executor.wrap do
        dispatch(request)
      end
    rescue ActiveRecord::RecordNotFound
      respond(404, error: "not_found")
    rescue WorkerJobs::InvalidLease, WorkerJobs::NotAuthorized, AudioSource::Unsupported, AudioSource::TooLarge, BrowserVad::Invalid
      respond(409, error: "job_unavailable")
    rescue JSON::ParserError, Rack::BadRequest, WorkerJobs::InvalidOutput
      respond(422, error: "invalid_output")
    end

    private

    def dispatch(request)
      if request.get? && (path = %r{\A/internal/ai/v1/organizations/([1-9][0-9]*)/feature_flags\z}.match(request.path_info))
        flags = FeatureFlags::Evaluator.new(organization: Organization.find(path[1])).snapshot
        return respond(200, data: flags)
      end
      return respond(404, error: "not_found") unless request.post?

      worker = WorkerJobs.new
      if request.path_info == "/internal/ai/v1/audio_jobs/claim"
        return respond(200, data: worker.claim)
      end

      path = %r{\A/internal/ai/v1/audio_jobs/([1-9][0-9]*)/(complete|fail)\z}.match(request.path_info)
      return respond(404, error: "not_found") unless path

      token = request.get_header("HTTP_X_AI_LEASE")
      if path[2] == "fail"
        worker.fail(job_id: path[1], token: token)
      else
        length = Integer(request.content_length, exception: false)
        return respond(413, error: "invalid_content_length") unless length&.between?(1, MAX_OUTPUT_BYTES)

        form = request.POST
        worker.complete(job_id: path[1], token: token, intervals: JSON.parse(form.fetch("intervals", "")), files: form.fetch("files", []))
      end
      respond(200, data: nil)
    end

    def respond(status, data)
      [ status, { "content-type" => "application/json", "cache-control" => "no-store" }, [ JSON.generate(data) ] ]
    end
  end
end
