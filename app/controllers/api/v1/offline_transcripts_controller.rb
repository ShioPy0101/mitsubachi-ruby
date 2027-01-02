# 端末に残してオフラインで読む文字起こし。権限は取得のたびに確かめ、端末はここでの応答に合わせて消す。
class Api::V1::OfflineTranscriptsController < ApplicationController
  before_action :authenticate_user!
  before_action :set_current_organization
  before_action :authorize_offline!

  # 保存済みのファイルを今も見られるか、変わっていないかを、まとめて確かめる。
  def index
    ids = Array(params[:ids]).first(AiMaterials::OfflineTranscript::MAX_ITEMS + 1).filter_map { |id| Integer(id.to_s, 10, exception: false) }
    if ids.size > AiMaterials::OfflineTranscript::MAX_ITEMS
      return render_api_error(:bad_request, "一度に確認できるのは#{AiMaterials::OfflineTranscript::MAX_ITEMS}件までです", status: :bad_request)
    end

    render json: { data: transcripts(DriveItems::Query.new(organization: current_organization).active.where(id: ids)).versions }
  end

  def show
    data = transcripts(DriveItems::Query.new(organization: current_organization).active).find(params[:id])
    return render_not_found unless data

    render json: { data: data }
  end

  private

  def transcripts(items)
    AiMaterials::OfflineTranscript.new(organization: current_organization, items: items)
  end

  # システム管理者でも、所属していない組織のものは端末に残させない。enabled? は有効な所属を求める。
  def authorize_offline!
    response.headers["Cache-Control"] = "private, no-store"
    policy = AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization)
    return if policy.stores_offline?

    render_api_error(:forbidden, "この組織の文字起こしは端末に保存できません", status: :forbidden)
  end
end
