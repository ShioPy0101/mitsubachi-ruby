class Api::V1::AiAudioJobsController < ApplicationController
  MAX_SOURCES = 20
  UUID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i

  before_action :authenticate_user!
  before_action :set_current_organization
  before_action :authorize_jobs!

  rescue_from AiMaterials::AudioSource::Unsupported, with: -> {
    render_api_error(:unsupported_audio, "MP3、WAV、FLACの音声ファイルを指定してください", status: :unsupported_media_type)
  }
  rescue_from AiMaterials::AudioSource::TooLarge, with: -> {
    render_api_error(:payload_too_large, "音声ファイルが上限を超えています", status: :content_too_large)
  }

  rescue_from AiMaterials::BrowserVad::Invalid, with: -> {
    render_api_error(:invalid_browser_vad, "発話区間または元音声の版を確認できません", status: :unprocessable_content)
  }

  def create
    ids = params[:source_ids]
    raw_destination = params[:destination_id]
    submission = params[:submission_id]
    unless ids.is_a?(Array) && ids.length.between?(1, MAX_SOURCES) && ids.all? { |id| valid_id?(id) } &&
        (raw_destination.nil? || valid_id?(raw_destination)) && submission.is_a?(String) && UUID.match?(submission)
      return render_api_error(:bad_request, "素材と保存先を指定してください", status: :bad_request)
    end
    destination = if raw_destination
      current_organization.drive_items.active.directory.find(raw_destination)
    end
    sources = current_organization.drive_items.active.find(ids.uniq)
    sources.each { |source| AiMaterials::AudioSource.path!(source) }
    vad = request.request_parameters["browser_vad"]
    if vad && !FeatureFlags::Evaluator.new(organization: current_organization).enabled?(AiMaterials::BrowserVad::KEY)
      return render_api_error(:forbidden, "ブラウザでの発話区間検出は利用できません", status: :forbidden)
    end
    results = vad.nil? ? {} : validate_browser_vad!(vad, sources)
    jobs = current_membership.with_lock do
      scope = jobs_for_membership
      existing = scope.where(submission_id: submission).order(:source_id).to_a
      if existing.any?
        next existing if existing.map(&:source_id) == ids.uniq.sort && existing.all? { |job| job.destination_id == destination&.id && job.browser_vad == results[job.source_id] }
        next nil
      end
      # 分割は推論枠を消費しないが、同じメンバーの保留ジョブで滞留しないよう上限を設ける。
      next :limited if scope.where(state: %w[queued running]).count + sources.size > MAX_SOURCES

      sources.map do |source|
        job = scope.create!(source: source, destination: destination, organization: current_organization, submission_id: submission, browser_vad: results[source.id])
        vad = job.browser_vad
        AiAuditEvent.create!(organization: current_organization, actor_user: current_user,
          audio_job_id: job.id, event: "queued", operation: "split",
          details: { method: vad ? "browser_vad" : "ffmpeg", source_id: source.id, segment_count: vad&.fetch("segment_count") })
        job
      end
    end
    if jobs == :limited
      return render_api_error(:too_many_audio_jobs, "処理待ちの音声素材が上限に達しました", status: :too_many_requests)
    end
    return render_api_error(:conflict, "送信IDが別の操作で使用されています", status: :conflict) unless jobs

    render json: { data: jobs.map(&:status_json) }, status: :accepted
  end

  def show
    response.headers["Cache-Control"] = "private, no-store"
    render json: { data: jobs_for_membership.find(params[:id]).status_json }
  end

  def index
    submission = params[:submission_id]
    if submission.present? && !(submission.is_a?(String) && UUID.match?(submission))
      return render_api_error(:bad_request, "送信IDを指定してください", status: :bad_request)
    end

    response.headers["Cache-Control"] = "private, no-store"
    jobs = jobs_for_membership
    jobs = submission.present? ? jobs.where(submission_id: submission).order(:id) : jobs.order(id: :desc).limit(MAX_SOURCES)
    render json: { data: jobs.includes(:source).map(&:status_json) }
  end

  private

  def validate_browser_vad!(payload, sources)
    raise AiMaterials::BrowserVad::Invalid unless payload.is_a?(Hash) && payload.keys.sort == sources.map { |item| item.id.to_s }.sort

    sources.to_h do |source|
      [ source.id, AiMaterials::BrowserVad.validate!(payload.fetch(source.id.to_s), source) ]
    end
  end

  def authorize_jobs!
    policy = AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization)
    return if current_membership && (policy.allowed?(:split) || (action_name != "create" && policy.allowed?(:analyze)))

    render_api_error(:forbidden, "音声素材の分割を実行できません", status: :forbidden)
  end

  def jobs_for_membership
    AiAudioJob.where(organization: current_organization, organization_membership: current_membership)
  end

  def valid_id?(id)
    id.is_a?(Integer) && id.positive? && id <= 9_223_372_036_854_775_807
  end
end
