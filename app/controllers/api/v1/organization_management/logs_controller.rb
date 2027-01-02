class Api::V1::OrganizationManagement::LogsController < Api::V1::OrganizationManagement::BaseController
  # 認証・アカウント・招待・AI 基盤の履歴はシステム管理のみに公開する。
  OPERATIONS = %w[
    organization.settings_updated organization.upload_policy_updated organization.membership_created organization.membership_updated
    drive_item.created drive_item.updated drive_item.moved drive_item.deleted drive_item.restored
    drive_item.purged drive_item.bulk_moved drive_item.bulk_deleted drive_item.bulk_restored
    drive_item.bulk_purged drive_item.replaced_from_trash drive_item.download_folder
    drive_item.tags_updated tag.updated tag.deleted
    external_share.created external_share.updated external_share.revoked external_share.opened
    external_share.folder_opened
  ].freeze

  def operations
    scope = @managed_organization.operation_logs.where(operation_type: OPERATIONS)
                                 .visible_to(current_user)
    rows, meta = log_page(scope)
    names = member_names(rows.map(&:actor_user_id))
    names_by_target = {
      "DriveItem" => file_names(target_ids(rows, "DriveItem")),
      "Tag" => tag_names(target_ids(rows, "Tag"))
    }
    render json: { data: rows.map { |log|
      log.slice(:id, :operation_type, :result, :occurred_at, :actor_kind).merge(
        actor_name: names[log.actor_user_id],
        target_name: names_by_target.dig(log.target_type, log.target_id)
      )
    }, meta: meta }
  end

  def file_accesses
    # 件数とページ数からも存在が分からないよう、ページ分割の前に閲覧可能な履歴へ絞る。
    scope = @managed_organization.drive_item_access_logs.visible_to(current_user)
                                 .visible_in_organization_management(@managed_organization)
    rows, meta = log_page(scope)
    names = member_names(rows.map(&:user_id))
    filenames = file_names(rows.map(&:drive_item_id))
    render json: { data: rows.map { |log|
      log.slice(:id, :action, :occurred_at, :actor_kind).merge(
        actor_name: names[log.user_id], filename: filenames[log.drive_item_id]
      )
    }, meta: meta }
  end

  private

  def log_page(scope)
    records, meta = paginate(scope.order(occurred_at: :desc, id: :desc))
    [ records.to_a, meta ]
  end

  def target_ids(rows, type)
    rows.filter_map { |log| log.target_id if log.target_type == type }
  end

  # ログのメタデータを経由せず、対象組織の現在の公開情報のみを表示する。
  def member_names(ids)
    @managed_organization.organization_memberships.where(status: %i[active suspended], user_id: ids.compact)
                         .includes(:user).to_h { |membership| [ membership.user_id, membership.user.safe_display_name ] }
  end

  def file_names(ids)
    @managed_organization.drive_items.where(id: ids.compact).select(:id, :name, :extension).to_h { |item| [ item.id, item.filename ] }
  end

  # 何を削除したか分かるよう、削除済みのタグ（行は残る）も含める。改名の履歴には現在の名前が出る。
  def tag_names(ids)
    @managed_organization.tags.where(id: ids).pluck(:id, :name).to_h
  end
end
