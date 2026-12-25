# 一括処理型のAI素材整理。開始と履歴・進捗を扱う。始めた後の個別のジョブの操作（再試行、ブラウザ処理、
# 利用枠待ちの取り消し）は、方式によらず ai_audio_jobs の API を使う。
class Api::V1::AiAudioSubmissionsController < ApplicationController
  include AiAudioSubmissionErrors

  PER_PAGE = 20
  # position 列（integer）に収まらない値で問い合わせない。
  MAX_POSITION = 2**31 - 2

  before_action :authenticate_user!
  before_action :set_current_organization
  before_action :authorize_submissions!

  # 履歴は新しい順。続きは meta.next_before を before に渡して読む（処理中に行が増えてもずれない）。
  def index
    response.headers["Cache-Control"] = "private, no-store"
    before = params[:before]
    if before.present? && !AiMaterials::StartSubmission.valid_id?(Integer(before, exception: false))
      return render_api_error(:bad_request, "履歴の位置が正しくありません", status: :bad_request)
    end

    scope = submissions
    scope = scope.where(id: ...before.to_i) if before.present?
    page = scope.order(id: :desc).limit(PER_PAGE + 1).to_a
    records = page.first(PER_PAGE)
    progress = AiMaterials::SubmissionProgress.for(records)
    materials = AiMaterials::SubmissionMaterials.counts(records)
    render json: { data: records.map { |record| submission_json(record, progress).merge(material_count: materials.fetch(record.id, 0)) },
      meta: { next_before: (records.last.id if page.size > PER_PAGE) }, usage: quota.usage }
  end

  def show
    response.headers["Cache-Control"] = "private, no-store"
    record = submissions.find_by!(submission_id: requested_id)
    jobs = record.ai_audio_jobs.where(organization: current_organization).order(:id)
      .includes(:source, :ai_audio_submission, ai_audio_segments: :ai_audio_analysis)
    counts = jobs.to_h { |job| [ job.id, AiMaterials::SubmissionMaterials.count_for(job) ] }
    render json: { data: submission_json(record, AiMaterials::SubmissionProgress.for([ record ])).merge(material_count: counts.values.sum,
      jobs: jobs.map { |job| job.status_json.merge(material_count: counts.fetch(job.id)) }) }
  end

  # 1つの元音声から生成した素材の一覧。素材は多くなり得るので、詳細には含めず、開いた元音声の分だけ読む。
  def materials
    response.headers["Cache-Control"] = "private, no-store"
    after = params[:after].present? ? Integer(params[:after], 10, exception: false) : 0
    unless after&.between?(0, MAX_POSITION)
      return render_api_error(:bad_request, "素材の位置が正しくありません", status: :bad_request)
    end

    # 本人の submission の中からジョブを探すので、別の組織・別のメンバー・別の submission のジョブは存在しないものとして扱う。
    record = submissions.find_by!(submission_id: requested_id)
    job = record.ai_audio_jobs.where(organization: current_organization).find(params[:job_id])
    render json: AiMaterials::SubmissionMaterials.new(organization: current_organization, job: job).page(after: after)
  end

  def create
    jobs = AiMaterials::StartSubmission.new(user: current_user, membership: current_membership, organization: current_organization,
      mode: "batch", input: request.request_parameters).call
    record = jobs.first.ai_audio_submission
    data = submission_json(record, AiMaterials::SubmissionProgress.for([ record ])).merge(jobs: jobs.map(&:status_json))
    render json: { data: data, usage: quota.usage }, status: :accepted
  end

  private

  # 入口を閉じた後も、始めた処理の進捗と履歴は読める。開始の可否は StartSubmission が確認する。
  def authorize_submissions!
    policy = AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization)
    return if current_membership && policy.enabled?

    render_api_error(:forbidden, "一括処理を利用できません", status: :forbidden)
  end

  # 履歴はジョブと同じく、始めた本人のものだけを返す。回数（usage）はテナント全体の値。
  def submissions
    AiAudioSubmission.batch.where(organization: current_organization, organization_membership: current_membership)
  end

  # uuid の列に不正な文字列を渡さず、存在しない送信IDとして扱う。
  def requested_id
    id = params[:submission_id]
    raise ActiveRecord::RecordNotFound unless AiMaterials::StartSubmission.valid_token?(id)

    id
  end

  def quota
    AiMaterials::SubmissionQuota.new(current_organization)
  end

  def submission_json(record, progress)
    { submission_id: record.submission_id, processing_mode: record.processing_mode, started_at: record.started_at, **progress.fetch(record.id) }
  end
end
