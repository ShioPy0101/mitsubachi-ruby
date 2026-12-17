# 全体補正のカンバン（システム管理者向け・読み取り専用）。ファイル単位と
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
end
