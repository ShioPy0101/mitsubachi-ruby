# 一括処理型のAI素材整理。開始と履歴・進捗を扱う。始めた後の個別のジョブの操作（再試行、ブラウザ処理、
# 利用枠待ちの取り消し）は、方式によらず ai_audio_jobs の API を使う。
class Api::V1::AiAudioSubmissionsController < ApplicationController
  include AiAudioSubmissionErrors
  include AiAudioHistoryAccess

  # position 列（integer）に収まらない値で問い合わせない。
  MAX_POSITION = 2**31 - 2

  before_action :authenticate_user!
  before_action :set_current_organization
  before_action :authorize_submission_view!, except: :create
  before_action :authorize_submissions!, only: :create

  # 履歴は新しい順。続きは meta.next_before を before に渡して読む（処理中に行が増えてもずれない）。
  def index
    response.headers["Cache-Control"] = "private, no-store"
    records, next_before = history_page(submissions.includes(organization_membership: :user))
    return if performed?

    progress = AiMaterials::SubmissionProgress.for(records)
    materials = AiMaterials::SubmissionMaterials.counts(records)
    render json: { data: records.map { |record| submission_json(record, progress).merge(material_count: materials.fetch(record.id, 0)) },
      meta: { next_before: next_before }, usage: quota.usage }
  end

  def show
    response.headers["Cache-Control"] = "private, no-store"
    record = requested_submission
    jobs = record.ai_audio_jobs.where(organization: current_organization).order(:id)
      .includes(*JOB_STATUS_INCLUDES)
    counts = jobs.to_h { |job| [ job.id, AiMaterials::SubmissionMaterials.count_for(job) ] }
    render json: { data: submission_json(record, AiMaterials::SubmissionProgress.for([ record ])).merge(material_count: counts.values.sum,
      jobs: jobs.map { |job| job.status_json.merge(material_count: counts.fetch(job.id), **history_origin(job)) }) }
  end

  # 1つの元音声から生成した素材の一覧。素材は多くなり得るので、詳細には含めず、開いた元音声の分だけ読む。
  def materials
    response.headers["Cache-Control"] = "private, no-store"
    after = params[:after].present? ? Integer(params[:after], 10, exception: false) : 0
    unless after&.between?(0, MAX_POSITION)
      return render_api_error(:bad_request, "素材の位置が正しくありません", status: :bad_request)
    end

    # 閲覧できる submission の中からジョブを探すので、別の組織・別の submission のジョブと、システム管理者以外には
    # 別のメンバーのジョブも、存在しないものとして扱う。
    record = requested_submission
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

  # 入口を閉じた後も、始めた処理の進捗と履歴は読める。
  def authorize_submission_view!
    return if ai_access.viewable?

    render_api_error(:forbidden, "一括処理の履歴を閲覧できません", status: :forbidden)
  end

  # 入口が開いているかは StartSubmission が確認する。
  def authorize_submissions!
    return if current_membership && ai_access.enabled?

    render_api_error(:forbidden, "一括処理を利用できません", status: :forbidden)
  end

  # 履歴はジョブと同じく、始めた本人のものだけを返す。システム管理者には組織の全員のものを返す。
  # 回数（usage）はテナント全体の値。
  def submissions
    readable_history(AiAudioSubmission.batch)
  end

  # 処理の識別子は AiAudioSubmission#id。送信ID（submission_id）は、利用者の端末が二重に始めないために付ける値で、
  # 一意なのはメンバーの中だけなので、複数のメンバーの履歴を読むシステム管理者には処理を1つに決められない。
  # 送信IDの URL は更新前の画面のために残すが、本人の処理だけを探し、別のメンバーの処理とは取り違えない。
  def requested_submission
    id = params[:id].to_s
    return submissions.find(id) if id.match?(/\A[1-9][0-9]*\z/) && AiMaterials::StartSubmission.valid_id?(id.to_i)
    raise ActiveRecord::RecordNotFound unless current_membership && AiMaterials::StartSubmission.valid_token?(id)

    submissions.find_by!(submission_id: id, organization_membership: current_membership)
  end

  def quota
    AiMaterials::SubmissionQuota.new(current_organization)
  end

  def submission_json(record, progress)
    { id: record.id, submission_id: record.submission_id, processing_mode: record.processing_mode, started_at: record.started_at, **progress.fetch(record.id), **history_origin(record) }
  end
end
