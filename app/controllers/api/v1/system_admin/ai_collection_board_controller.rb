# 全体補正のカンバン（システム管理者向け）。ファイル単位と
# リクエスト単位を切り替えて返す。画面が開いている間だけ取得される。
class Api::V1::SystemAdmin::AiCollectionBoardController < Api::V1::SystemAdmin::BaseController
  def show
    response.headers["Cache-Control"] = "private, no-store"
    board = AiMaterials::CollectionReviewBoard.new(organization_id: params[:organization_id], submission_id: params[:submission_id])
    data = params[:view] == "requests" ? board.requests : board.files
    render json: { data: data.merge(view: params[:view] == "requests" ? "requests" : "files", generated_at: Time.current.utc.iso8601) }
  rescue ArgumentError
    render json: { error: { code: "invalid_parameter", message: "絞り込みの値が不正です" } }, status: :unprocessable_entity
  end

  # 利用枠の回復待ちを取り消す。完了した工程と素材は残り、後から再試行で再開できる。
  def cancel_quota_wait
    job = AiAudioJob.find_by(id: params[:audio_job_id])
    return render_not_found unless job

    stages = AiMaterials::QuotaWaitCancel.call(job, actor: current_user, via: "system_admin")
    if stages.empty?
      return render json: { error: { code: "conflict", message: "取り消せる利用枠の回復待ちはありません" } }, status: :conflict
    end

    render json: { data: { audio_job_id: job.id, cancelled_stages: stages } }, status: :accepted
  end
end
