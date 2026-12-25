# 組織のタグの一覧・改名・削除。
#
# 新規作成の API は提供しない（タグは自動処理だけが作る）。ファイルへの付与・解除は
# DriveItemsController#bulk_update_tags で、ファイルの操作と同じ権限で行う。
class Api::V1::TagsController < ApplicationController
  before_action :authenticate_user!
  before_action :set_current_organization
  before_action :require_tag_manager!, only: %i[update destroy]
  before_action :set_tag, only: %i[update destroy]

  def index
    page = params[:page].to_i.clamp(1, 100_000)
    per_page = params[:per_page].present? ? params[:per_page].to_i.clamp(1, 100) : 50
    tags = current_organization.tags.active
    tags = tags.name_matching(params[:q]) if params[:q].present?
    total_count = tags.count
    rows = tags.order(:normalized_name, :id).offset((page - 1) * per_page).limit(per_page).to_a
    counts = file_counts(rows)

    render json: {
      data: rows.map { |tag| tag_json(tag, counts.fetch(tag.id, 0)) },
      meta: { current_page: page, per_page: per_page, total_pages: (total_count.to_f / per_page).ceil, total_count: total_count }
    }
  end

  def update
    before = @tag.name
    @tag.name = params[:name].is_a?(String) ? params[:name] : nil
    return render_validation_failed(@tag.errors.map(&:message)) unless @tag.save

    record_operation!(operation_type: "tag.updated", target: @tag, changes: { name: [ before, @tag.name ] }) if before != @tag.name
    render json: { data: tag_json(@tag, file_counts([ @tag ]).fetch(@tag.id, 0)) }
  rescue ActiveRecord::RecordNotUnique
    render_api_error(:conflict, "同じ名前のタグがあります", status: :conflict)
  end

  # 行は残し、自動処理が同じ名前のタグを作り直さないようにする（Tags::Catalog）。
  def destroy
    removed = @tag.with_lock do
      @tag.update!(deleted_at: Time.current)
      @tag.drive_item_tags.delete_all
    end
    record_operation!(operation_type: "tag.deleted", target: @tag, metadata: { assignment_count: removed })
    head :no_content
  end

  private

  # 改名と削除は組織のすべてのファイルに影響するので、組織の管理者に限る。
  def require_tag_manager!
    return if current_user.system_admin? || current_membership&.organization_admin?

    render_api_error(:forbidden, "タグを変更する権限がありません", status: :forbidden)
  end

  def set_tag
    @tag = current_organization.tags.active.find(params[:id])
  end

  # ゴミ箱のファイルは一覧にも検索にも出ないので、件数にも含めない。
  def file_counts(tags)
    current_organization.drive_item_tags.visible.where(tag_id: tags.map(&:id))
      .joins(:drive_item).merge(DriveItem.active.where(organization_id: current_organization.id)).group(:tag_id).count
  end

  def tag_json(tag, file_count)
    { id: tag.id, name: tag.name, file_count: file_count }
  end
end
