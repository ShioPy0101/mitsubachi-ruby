require "fileutils"
require "securerandom"

class Api::V1::DriveItemsController < ApplicationController
  DuplicateNameError = Class.new(StandardError)
  ReplaceTargetPurgedError = Class.new(StandardError)
  Mp3RequiredError = Class.new(StandardError)
  UnreadableFileError = Class.new(StandardError)

  rescue_from ActiveRecord::RecordNotFound, with: :render_not_found

  before_action :authenticate_user!
  before_action :set_current_organization, if: :organization_path_scope?
  before_action :require_drive_organization!
  before_action :set_active_drive_item, only: %i[show ai_analysis transcript_matches audio_split_relations audio_transcripts audio_transcript_spans audio_transcript_revisions create_audio_transcript_revision create_audio_export download_audio_export update move destroy]
  before_action :set_deleted_drive_item, only: %i[restore restore_preview purge]
  before_action :set_deliverable_drive_item, only: %i[preview thumbnail playback download stream]
  around_action :observe_upload_request, only: :create

  def index
    @drive_items =
      drive_item_query.list(parent_id: params[:parent_id])

    render json: active_drive_items_json(@drive_items)
  end

  def search
    query = params[:q].to_s.strip
    scope = params[:scope].presence || "current"
    page = [ params[:page].to_i, 1 ].max
    per_page = params[:per_page].present? ? params[:per_page].to_i.clamp(1, 50) : 20

    items = drive_item_query.active.includes(:owner_user, :parent)
    items = items.where(parent_id: params[:parent_id]) if scope == "current"
    if params[:target] == "tag"
      items = drive_item_query.tagged(items, tag_id: params[:tag_id], name: query)
    elsif query.present?
      items = apply_drive_item_search(items, query)
    end

    total_count = items.count
    # 同じ名前のファイルがページの境目で重複・欠落しないよう、最後に ID で順序を決める。
    drive_items = items.order(item_type: :desc, name: :asc, id: :asc).offset((page - 1) * per_page).limit(per_page)

    render json: {
      data: active_drive_items_json(drive_items),
      meta: {
        current_page: page,
        per_page: per_page,
        total_pages: (total_count.to_f / per_page).ceil,
        total_count: total_count
      }
    }
  end

  # 文字起こしの検索。ファイル名の検索（search）とは権限も返す形も違うので、別のエンドポイントにする。
  def transcript_search
    return unless authorize_audio_transcript_view!

    per_page = params[:per_page].present? ? params[:per_page].to_i.clamp(1, 50) : 20
    items = drive_item_query.active.file
    items = items.where(parent_id: params[:parent_id].presence) if (params[:scope].presence || "current") == "current"
    result = transcript_search_in(items).files(page: transcript_page, per_page: per_page)
    files = preload_tags(drive_item_query.active.includes(:owner_user, :parent).where(id: result.rows.pluck(:drive_item_id))).index_by(&:id)

    render json: {
      # 検索の直後にゴミ箱へ移されたファイルは返さない。
      data: result.rows.filter_map do |row|
        file = files[row[:drive_item_id]]
        { file: drive_item_json(file), **row.slice(:match_count, :matches) } if file
      end,
      meta: transcript_page_meta(result, per_page)
    }
  end

  # 1 つのファイルの一致箇所の続き。transcript_search が返すのは各ファイルの 1 ページ目だけ。
  def transcript_matches
    return unless authorize_audio_transcript_view!

    result = transcript_search_in(drive_item_query.active.file.where(id: @drive_item.id)).matches(page: transcript_page)
    render json: { data: result.rows, meta: transcript_page_meta(result, AiMaterials::TranscriptSearch::MATCHES_PER_PAGE) }
  end

  def check_name
    name = params[:name].to_s
    item_type = params[:item_type].to_s
    parent_id = normalized_parent_id

    unless name.present?
      render_api_error(:validation_failed, "名前を指定してください", status: :unprocessable_content)
      return
    end

    unless valid_item_type?(item_type)
      render_api_error(:validation_failed, "ファイルタイプは file または directory のいずれかである必要があります", status: :unprocessable_content)
      return
    end

    return unless validate_parent_id(
      parent_id,
      not_found_message: "指定された親フォルダが見つかりません",
      invalid_message: "親にはディレクトリを指定してください"
    )

    extension = item_type == "file" ? normalized_extension : nil
    conflict = name_conflict(parent_id:, name:, extension:)
    available = !conflict.conflict?

    render json: {
      available: available,
      name: name,
      filename: conflict.filename,
      parent_id: parent_id,
      extension: extension,
      conflict: available ? nil : conflict.details.except(:code, :message)
    }
  end

  def create
    name = params[:name]
    parent_id = normalized_parent_id
    item_type = params[:item_type]

    unless valid_item_type?(item_type)
      render_api_error(:validation_failed, "ファイルタイプは file または directory のいずれかである必要があります", status: :unprocessable_content)
      return
    end

    if file_item_without_upload?(item_type)
      render_api_error(:invalid_file, "ファイルが指定されていません", status: :unprocessable_content)
      return
    end

    if directory_item_with_upload?(item_type)
      render_api_error(:invalid_file, "ディレクトリ作成時にファイルは指定できません", status: :unprocessable_content)
      return
    end

    return unless validate_parent_id(parent_id, not_found_message: "指定された親フォルダが見つかりません", invalid_message: "親にはディレクトリを指定してください")

    extension = item_type == "file" ? get_extension_from_filename(params[:file].original_filename) : nil
    upload_id = normalized_upload_id
    unless valid_upload_resolution_policy?(upload_id)
      return
    end

    @drive_item = current_organization.drive_items.new(
      name: name,
      item_type: item_type,
      parent_id: parent_id,
      owner_user: current_user,
      upload_ip_address: request.remote_ip
    )
    upload_attempt = upload_attempt_for(upload_id)

    if item_type == "file"
      uploaded_file = params[:file]
      ai_intake = params[:organize_after_upload] == "true"
      if ai_intake
        policy = AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization)
        unless policy.enabled?
          return render_api_error(:forbidden, "AI素材アップロードの利用権限がありません", status: :forbidden)
        end
      end
      if upload_too_large?(uploaded_file) || (ai_intake && uploaded_file.size > AiMaterials::Limits.max_source_bytes)
        render_api_error(:payload_too_large, "ファイルサイズが上限を超えています", status: :content_too_large)
        return
      end

      # 明らかに入らないファイルは書き込む前に拒む。ゴミ箱の同じファイルとの置換は使用量が増えない。
      begin
        storage_quota.check!(uploaded_file.size) if replace_trashed_drive_item_id.blank?
      rescue DriveItems::StorageQuota::Exceeded => error
        return render_storage_limit(error)
      end

      generated_storage_key = build_storage_key(extension)
      stored_file = nil

      begin
        upload_attempt.lock!
        return if render_completed_upload_attempt(upload_attempt)

        retry_upload_attempt!(upload_attempt) if upload_attempt.retryable? || upload_attempt.stalled?
        return if render_processing_upload_attempt(upload_attempt)
        return unless transition_upload_attempt_or_processing(upload_attempt, :start_staging)
        stored_file = save_uploaded_file(uploaded_file, generated_storage_key)
        upload_attempt.update!(
          file_hash: stored_file.sha256,
          staging_path: stored_file.temporary_path.to_s,
          storage_key: stored_file.storage_key
        )
        upload_attempt.transition!(:staging_succeeded)
      rescue DriveItems::StoredFileInspector::UploadTooLargeError
        transition_if_allowed(upload_attempt, :staging_failed)
        render_api_error(:payload_too_large, "ファイルサイズが上限を超えています", status: :content_too_large)
        return
      end

      upload_hash = stored_file.sha256
      upload_attempt.transition!(:start_validation)
      # クライアント側の変換だけではポリシーを迂回できるため、保存前に実データも確認する。
      if current_organization.ai_usage_policy.force_mp3_uploads? &&
          AiMaterials::AudioSource.mp3_required?(extension, stored_file.temporary_path)
        upload_attempt.transition!(:validation_failed)
        stored_file.cleanup_temporary!
        return render_api_error(:mp3_upload_required, "この組織ではWAVをそのまま保存できません。", status: :unsupported_media_type)
      end
      if (ai_intake || current_organization.audio_only_uploads?) &&
          !AiMaterials::AudioSource::TYPES.fetch(extension.to_s.downcase, []).include?(Marcel::MimeType.for(stored_file.temporary_path))
        upload_attempt.transition!(:validation_failed)
        stored_file.cleanup_temporary!
        return render_api_error(:unsupported_audio, "MP3・WAV・FLACの音声ファイルを指定してください", status: :unsupported_media_type)
      end
      replace_target = nil
      if replace_trashed_drive_item_id.present?
        replace_target = replace_target_for_upload(upload_hash)
        stored_file.cleanup_temporary! if performed?
        return if performed?
      end

      if duplicate_active_item?(parent_id:, name:, extension:)
        upload_attempt.transition!(:validation_blocked, reason: :duplicate_name)
        stored_file.cleanup_temporary!
        render_name_conflict(name, parent_id:, extension:)
        return
      end
      upload_attempt.transition!(:validation_succeeded)

      if replace_target.present?
        replace_trashed_upload!(stored_file:, upload_hash:, extension:, replace_target:, upload_attempt:)
        return
      end

      begin
        ActiveRecord::Base.transaction do
          upload_attempt.transition!(:start_commit)
          lock_active_parent!(parent_id)
          raise DuplicateNameError if duplicate_active_item?(parent_id:, name:, extension:)
          storage_quota.reserve!(stored_file.byte_size)

          @drive_item.storage_key = stored_file.storage_key
          @drive_item.extension = extension
          @drive_item.file_hash = stored_file.sha256
          @drive_item.file_size = stored_file.byte_size
          @drive_item.content_type = stored_file.content_type
          @drive_item.save!
          upload_attempt.update!(drive_item: @drive_item)
          upload_attempt.transition!(:commit_succeeded)
        end
        upload_attempt.transition!(:start_publish)
        stored_file.publish!
        upload_attempt.transition!(:publish_succeeded)
        record_drive_item_event!("drive_item.created", @drive_item)
        render json: drive_item_json(@drive_item), status: :created
      rescue DriveItems::StorageQuota::Exceeded => error
        transition_if_allowed(upload_attempt, :commit_blocked, reason: :storage_limit)
        render_storage_limit(error)
      rescue DuplicateNameError
        transition_if_allowed(upload_attempt, :commit_blocked, reason: :duplicate_name)
        render_name_conflict(name, parent_id:, extension:)
      rescue ActiveRecord::RecordNotFound
        transition_if_allowed(upload_attempt, :commit_blocked, reason: :invalid_parent)
        render_api_error(:invalid_parent, "指定された親フォルダが見つかりません", status: :not_found)
      rescue ActiveRecord::RecordNotUnique => error
        render_upload_unique_conflict(error, name:, parent_id:, extension:, upload_attempt:)
      rescue ActiveRecord::RecordInvalid => error
        transition_if_allowed(upload_attempt, :commit_failed)
        render_validation_failed(error.record)
      rescue ActiveRecord::ActiveRecordError => error
        transition_if_allowed(upload_attempt, :commit_failed)
        Rails.logger.error("[drive_items.create] failed to save drive_item error=#{error.class}: #{error.message}")
        render_api_error(:validation_failed, "ファイルを保存できませんでした", status: :unprocessable_content)
      rescue SystemCallError => error
        transition_if_allowed(upload_attempt, :publish_failed)
        compensate_unpublished_drive_item!(@drive_item)
        Rails.logger.error("[drive_items.create] failed to publish storage error=#{error.class}: #{error.message}")
        render_api_error(:storage_publish_failed, "ファイルを確定できませんでした", status: :internal_server_error)
      ensure
        stored_file&.cleanup_temporary!
      end
    else
      @drive_item.extension = nil
      @drive_item.storage_key = nil
      @drive_item.blob_path = nil
      @drive_item.file_hash = nil
      @drive_item.file_size = nil
      @drive_item.content_type = nil

      begin
        upload_attempt.lock!
        return if render_completed_upload_attempt(upload_attempt)
        retry_upload_attempt!(upload_attempt) if upload_attempt.retryable? || upload_attempt.stalled?
        return if render_processing_upload_attempt(upload_attempt)
        return unless transition_upload_attempt_or_processing(upload_attempt, :start_staging)
        upload_attempt.transition!(:staging_succeeded)
        upload_attempt.transition!(:start_validation)
        if duplicate_active_item?(parent_id:, name:, extension:)
          upload_attempt.transition!(:validation_blocked, reason: :duplicate_name)
          render_name_conflict(name, parent_id:, extension:)
          return
        end
        ActiveRecord::Base.transaction do
          upload_attempt.transition!(:validation_succeeded)
          upload_attempt.transition!(:start_commit)
          lock_active_parent!(parent_id)
          raise DuplicateNameError if duplicate_active_item?(parent_id:, name:, extension:)
          @drive_item.save!
          upload_attempt.update!(drive_item: @drive_item)
          upload_attempt.transition!(:commit_succeeded)
        end
        upload_attempt.transition!(:start_publish)
        upload_attempt.transition!(:publish_succeeded)
        record_drive_item_event!("drive_item.created", @drive_item)
        render json: drive_item_json(@drive_item), status: :created
      rescue DuplicateNameError
        transition_if_allowed(upload_attempt, :commit_blocked, reason: :duplicate_name)
        render_name_conflict(name, parent_id:, extension:)
      rescue ActiveRecord::RecordNotFound
        transition_if_allowed(upload_attempt, :commit_blocked, reason: :invalid_parent)
        render_api_error(:invalid_parent, "指定された親フォルダが見つかりません", status: :not_found)
      rescue ActiveRecord::RecordNotUnique => error
        render_upload_unique_conflict(error, name:, parent_id:, extension:, upload_attempt:)
      rescue ActiveRecord::RecordInvalid => error
        transition_if_allowed(upload_attempt, :commit_failed)
        render_validation_failed(error.record)
      end
    end
  rescue SystemCallError, IOError
    # ディスクの空き不足など。確定と公開の失敗は上で処理済みなので、ここに届くのは一時保存と検証の失敗だけ。
    stored_file&.cleanup_temporary!
    fail_interrupted_upload!(upload_attempt)
    raise
  end

  def show
    render json: drive_item_json(@drive_item, include_breadcrumbs: true)
  end

  def ai_analysis
    response.headers["Cache-Control"] = "private, no-store"
    return unless authorize_audio_transcript_view!

    segment = AiAudioSegment.joins(:ai_audio_job).where(ai_audio_jobs: { organization_id: current_organization.id })
      .where(drive_item: @drive_item).order(id: :desc).first
    # 命名のみで改名した元ファイルは、範囲ごとの結果をまとめてファイル全体の結果にする。
    if segment&.ai_audio_job&.naming_only?
      data = AiMaterials::SourceAnalysis.result_json(segment.ai_audio_job)
      data&.merge!(sentences: AiMaterials::TranscriptQuery.file_sentences(segment))
      return render json: { data: data }
    end

    text = AiMaterials::CollectionReview.final_texts(segment.ai_audio_job_id)[segment.id] if segment
    data = segment&.ai_audio_analysis&.result_json(collection_transcription: text)
    # 補正後の本文（collection_transcription など）は人の編集を含まないので、画面の本文には文章区間を使う。
    readable = data && data[:transcription_state] == "succeeded" && !data[:transcription_invalid]
    data[:sentences] = AiMaterials::TranscriptQuery.file_sentences(segment) if readable
    render json: { data: data }
  end

  def audio_transcripts
    return unless authorize_audio_transcript_view!

    render json: { data: transcript_query.runs }
  end

  def audio_transcript_spans
    return unless authorize_audio_transcript_view!

    query = transcript_query
    job = query.find_job(params[:job_id])
    page = (Integer(params[:page], exception: false) || 1).clamp(1, 100_000)
    data = case params[:view]
    when "materials" then query.materials_page(job, page)
    when "material_ranges" then query.material_ranges(job)
    else query.page(job, page)
    end
    render json: { data: data }
  end

  def create_audio_export
    return unless authorize_audio_export!

    query = transcript_query
    job = query.find_job(params[:job_id])
    result = AiMaterials::TranscriptExport.issue!(query: query, job: job, user: current_user,
      ids: params[:span_ids], selection: params.fetch(:selection, "spans"), before_ms: params.fetch(:before_ms, 1000), after_ms: params.fetch(:after_ms, 1000),
      gain_db: params.fetch(:gain_db, 0), channel_output: params.fetch(:channel_output, "source"), channel_use: params.fetch(:channel_use, "both"))
    render json: { data: result }, status: :created
  rescue AiMaterials::TranscriptExport::Invalid
    render_api_error(:unprocessable_entity, "ダウンロードする音声区間を確認してください", status: :unprocessable_entity)
  end

  # 文章区間の本文の修正履歴（AiMaterials::TranscriptRevisions）。
  def audio_transcript_revisions
    return unless authorize_audio_transcript_view!

    job, sentence = transcript_sentence
    render json: { data: transcript_revision_json(AiMaterials::TranscriptRevisions.show(job, sentence), job, sentence) }
  rescue AiMaterials::TranscriptRevisions::Invalid
    render_not_found
  end

  def create_audio_transcript_revision
    return unless authorize_audio_transcript_operation!

    job, sentence = transcript_sentence
    restore = params[:restore_revision]
    data = AiMaterials::TranscriptRevisions.revise!(job: job, sentence: sentence, user: current_user, base: params[:base_revision],
      text: restore.nil? ? params[:text] : nil, restore: restore)
    render json: { data: transcript_revision_json(data, job, sentence) }, status: :created
  rescue AiMaterials::TranscriptRevisions::Conflict => conflict
    render_api_error(:conflict, "ほかの人が先に修正しました。最新の本文を確認してください", status: :conflict, details: { current: transcript_revision_json(conflict.state, job, sentence) })
  rescue AiMaterials::TranscriptRevisions::Invalid
    render_api_error(:unprocessable_entity, "修正した本文を確認してください", status: :unprocessable_entity)
  end

  def download_audio_export
    return unless authorize_audio_export!

    AiMaterials::TranscriptExport.authorize!(query: transcript_query, token: params[:token], user: current_user, origin: request)
    response.headers["X-Accel-Redirect"] = "/internal/audio-exports/#{params[:token]}"
    head :ok
  rescue AiMaterials::TranscriptExport::Invalid
    render_not_found
  end

  def audio_split_relations
    response.headers["Cache-Control"] = "private, no-store"
    page = (Integer(params[:page], exception: false) || 1).clamp(1, 1000)
    relations = DriveItems::AudioSplitRelations.new(organization: current_organization,
      visible_items: drive_item_query.active)
    render json: { data: relations.for(@drive_item, page: page) }
  end

  def update
    before = @drive_item.slice("name", "parent_id")
    @drive_item.name = params[:name] if params[:name].present?

    if params.key?(:parent_id)
      new_parent_id = normalized_parent_id

      return unless validate_parent_id(new_parent_id, not_found_message: "指定された新しい親フォルダが見つかりません", invalid_message: "新しい親にはディレクトリを指定してください")

      @drive_item.parent_id = new_parent_id
    end

    if duplicate_active_item?(parent_id: @drive_item.parent_id, name: @drive_item.name, extension: @drive_item.extension, excluding_id: @drive_item.id)
      render_name_conflict(@drive_item.name, parent_id: @drive_item.parent_id, extension: @drive_item.extension)
      return
    end

    if @drive_item.save
      record_drive_item_event!(
        "drive_item.updated",
        @drive_item,
        changes: changed_values(before, @drive_item.slice("name", "parent_id"))
      )
      render json: drive_item_json(@drive_item)
    else
      render_validation_failed(@drive_item)
    end
  end

  def move
    parent_id = normalized_parent_id
    destination_organization = move_destination_organization(parent_id)
    return if performed?

    before = @drive_item.slice("parent_id", "organization_id")
    return unless assign_parent_for_move!(@drive_item, parent_id, destination_organization:)

    if duplicate_active_item?(
      organization: destination_organization,
      parent_id: @drive_item.parent_id,
      name: @drive_item.name,
      extension: @drive_item.extension,
      excluding_id: @drive_item.id
    )
      render_duplicate_name(
        @drive_item.name,
        organization: destination_organization,
        parent_id: @drive_item.parent_id,
        extension: @drive_item.extension
      )
      return
    end

    # 失敗した理由は move_drive_item_tree! が応答済み。ここで重ねて render すると 500 になる。
    return unless move_drive_item_tree!(@drive_item, destination_organization)

    record_drive_item_event!(
      "drive_item.moved",
      @drive_item,
      changes: changed_values(before, @drive_item.slice("parent_id", "organization_id")),
      metadata: { destination_organization_id: destination_organization.id }
    )
    render json: { data: drive_item_json(@drive_item), request_id: request.request_id }
  end

  def destroy
    before = @drive_item.deleted_at
    result = DriveItems::TrashService.new(drive_items: [ @drive_item ]).call
    unless result.success?
      render_api_error(error_code_for_status(result.status), result.message, status: result.status)
      return
    end

    @drive_item.reload
    record_drive_item_event!("drive_item.deleted", @drive_item, changes: { deleted_at: [ before, @drive_item.deleted_at ] })
    render json: { message: result.message }
  end

  def trash
    @drive_items =
      if params[:parent_id].present?
        DriveItems::TrashChildrenQuery.new(
          organization: current_organization,
          parent_id: params[:parent_id]
        ).call
      else
        DriveItems::TrashRootsQuery.new(organization: current_organization).call
      end
    render json: preload_tags(@drive_items).map { |drive_item| drive_item_json(drive_item) }
  end

  def bulk_move
    new_parent_id = normalized_parent_id
    destination_organization = move_destination_organization(new_parent_id)
    return if performed?
    return unless validate_parent_id(
      new_parent_id,
      organization: destination_organization,
      not_found_message: "指定された新しい親フォルダが見つかりません",
      invalid_message: "新しい親にはディレクトリを指定してください"
    )

    drive_items = active_drive_items_for_bulk.to_a
    drive_items.each do |drive_item|
      return if invalid_move_target?(drive_item, new_parent_id)

      if duplicate_active_item?(
        organization: destination_organization,
        parent_id: new_parent_id,
        name: drive_item.name,
        extension: drive_item.extension,
        excluding_id: drive_item.id
      )
        render_duplicate_name(
          drive_item.name,
          organization: destination_organization,
          parent_id: new_parent_id,
          extension: drive_item.extension
        )
        return
      end
    end

    update_drive_items!(drive_items) do |drive_item|
      old_parent_id = drive_item.parent_id
      old_organization_id = drive_item.organization_id
      drive_item.parent_id = new_parent_id
      raise ActiveRecord::Rollback unless move_drive_item_tree!(drive_item, destination_organization)

      record_drive_item_event!(
        "drive_item.moved",
        drive_item,
        changes: {
          parent_id: [ old_parent_id, new_parent_id ],
          organization_id: [ old_organization_id, destination_organization.id ]
        },
        metadata: {
          bulk: true,
          count: drive_items.size,
          destination_organization_id: destination_organization.id
        }
      )
    end
    record_bulk_drive_item_event!(
      "drive_item.bulk_moved",
      parent_id: new_parent_id,
      count: drive_items.size,
      destination_organization_id: destination_organization.id
    ) unless performed?

    render json: { message: "ファイルまたはフォルダを移動しました", organization_id: destination_organization.id } unless performed?
  end

  # 選択したファイルへの既存タグの付与・解除。1件だけの操作にも使う。
  def bulk_update_tags
    result = Tags::UpdateAssignments.new(organization: current_organization, user: current_user,
      drive_item_ids: params[:drive_item_ids], add_tag_ids: params[:add_tag_ids], remove_tag_ids: params[:remove_tag_ids]).call
    unless result.success?
      render_api_error(error_code_for_status(result.status), result.message, status: result.status)
      return
    end

    record_bulk_drive_item_event!("drive_item.tags_updated", count: result.item_count,
      added_tag_ids: params[:add_tag_ids], removed_tag_ids: params[:remove_tag_ids])
    render json: { message: result.message }
  end

  def bulk_delete
    result = DriveItems::TrashService.new(drive_items: active_drive_items_for_bulk.to_a).call
    unless result.success?
      render_api_error(error_code_for_status(result.status), result.message, status: result.status)
      return
    end

    record_bulk_drive_item_event!("drive_item.bulk_deleted") unless performed?

    render json: { message: result.message } unless performed?
  end

  def bulk_restore
    if params[:confirmation_token].present?
      restore_with_resolutions!(deleted_drive_items_for_bulk.map { |drive_item| { item_id: drive_item.id, resolution: "restore" } })
      return
    end

    if restore_resolution_items.present?
      restore_with_resolutions!(restore_resolution_items)
      return
    end

    deleted_drive_items_for_bulk.each do |drive_item|
      return unless restore_drive_item!(drive_item)
    end
    record_bulk_drive_item_event!("drive_item.bulk_restored") unless performed?

    render json: { message: "ファイルまたはフォルダを復元しました" } unless performed?
  end

  def bulk_download
    result = DriveItems::BulkDownloadService.new(
      organization: current_organization,
      drive_item_ids: params[:drive_item_ids]
    ).call

    unless result.success?
      render_api_error(error_code_for_status(result.status), result.error_message, status: result.status)
      return
    end

    record_bulk_download_access!(result.drive_items)
    send_zip_file(result)
  rescue StandardError => error
    result&.cleanup!
    record_archive_delivery_failure!(error, operation: "bulk_download")
    Rails.logger.error("[drive_items.bulk_download] failed to send zip error=#{error.class}: #{error.message}")
    return if performed?

    render_api_error(:validation_failed, "ZIPファイルを送信できませんでした", status: :unprocessable_content)
  end

  def preview
    deliver_drive_item(:preview)
  end

  def thumbnail
    deliver_thumbnail
  end

  # シークの正確な MP3 の再生専用ファイル。Original をそのまま読む波形生成・解析・download は stream / download を使う。
  def playback
    result = MediaPreviews::PlaybackDeliveryService.new(
      drive_item: @drive_item,
      current_user: current_user,
      request: request
    ).call
    unless result.success?
      code = result.status == :unsupported_media_type ? :unsupported_media_type : error_code_for_status(result.status)
      render_api_error(code, result.error_message, status: result.status)
      return
    end

    result.headers.each { |key, value| response.headers[key] = value }
    head result.status
  end

  def download
    return deliver_drive_item(:download) if @drive_item.file?

    download_folder
  end

  def stream
    deliver_drive_item(:stream)
  end

  def restore
    if params[:confirmation_token].present?
      restore_with_resolutions!([ { item_id: @drive_item.id, resolution: "restore" } ])
      return
    end

    resolution_items = restore_resolution_items
    if resolution_items.present?
      restore_with_resolutions!(resolution_items)
      return
    end

    restored_item = restore_drive_item!(@drive_item)
    render json: drive_item_json(restored_item) if restored_item && !performed?
  end

  def restore_preview
    render json: restore_preview_json([ @drive_item ], restore_resolution_items)
  end

  def bulk_restore_preview
    drive_items = deleted_drive_items_for_bulk.to_a
    render json: restore_preview_json(drive_items, restore_resolution_items)
  end

  def purge
    result = DriveItems::PurgeService.new(drive_item: @drive_item, actor_user: current_user).call
    unless result.success?
      render_api_error(error_code_for_status(result.status), result.message, status: result.status)
      return
    end

    record_drive_item_event!("drive_item.purged", @drive_item, changes: { purged_at: [ nil, @drive_item.purged_at ] })
    render json: { message: result.message }
  end

  def bulk_purge
    result = DriveItems::BulkPurgeService.new(
      organization: current_organization,
      drive_item_ids: bulk_drive_item_ids,
      actor_user: current_user
    ).call
    unless result.success?
      render_api_error(error_code_for_status(result.status), result.message, status: result.status)
      return
    end

    record_bulk_drive_item_event!("drive_item.bulk_purged", count: result.purged_count)
    render json: { message: result.message }
  end

  private

  def authorize_audio_transcript_view!
    response.headers["Cache-Control"] = "private, no-store"
    return true if AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization).viewable?

    render_api_error(:forbidden, "この音声の解析情報を閲覧できません", status: :forbidden)
    false
  end

  # 本文の修正。閲覧と違い、システム管理者にも AI の利用の許可と有効な所属を求める。
  def authorize_audio_transcript_operation!
    response.headers["Cache-Control"] = "private, no-store"
    return true if AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization).enabled?

    render_api_error(:forbidden, "この音声の解析結果を編集できません", status: :forbidden)
    false
  end

  # 音声区間の切り出し。本文の編集とは別の権限で、取得は TranscriptExport.claim! がファイルアクセス履歴に残す。
  def authorize_audio_export!
    response.headers["Cache-Control"] = "private, no-store"
    return true if AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization).exportable?

    render_api_error(:forbidden, "この音声の区間をダウンロードできません", status: :forbidden)
    false
  end

  def transcript_search_in(items)
    AiMaterials::TranscriptSearch.new(organization: current_organization, items: items, query: params[:q])
  end

  def transcript_page
    params[:page].to_i.clamp(1, 100_000)
  end

  def transcript_page_meta(result, per_page)
    { current_page: transcript_page, per_page: per_page, total_pages: result.total_count.fdiv(per_page).ceil, total_count: result.total_count }
  end

  def transcript_query
    AiMaterials::TranscriptQuery.new(organization: current_organization, source: @drive_item)
  end

  def transcript_sentence
    job = transcript_query.find_job(params[:job_id])
    [ job, job.ai_audio_transcript_sentences.find(params[:sentence_id]) ]
  end

  # 補正前の文字起こしと、文章生成モデルの補正結果は system_admin にだけ返す。組織の管理者を含む他の利用者には、項目があることも示さない。
  # 画面は保存・競合の応答で編集履歴を置き換えるので、取得だけでなくどの応答にも同じ形で含める。
  def transcript_revision_json(state, job, sentence)
    return state unless current_user.system_admin?

    state.merge({
      text_model_text: AiMaterials::TranscriptRevisions.text_model_text(job, sentence),
      raw_text: AiMaterials::TranscriptRevisions.raw_text(job, sentence)
    }.compact)
  end

  def set_active_drive_item
    @drive_item = drive_item_query.find_active(params[:id])
    return if @drive_item.present?

    render_not_found
  end

  def set_deleted_drive_item
    @drive_item = current_organization.drive_items.deleted.find_by(id: params[:id])
    return if @drive_item.present?

    render_not_found
  end

  def set_deliverable_drive_item
    @drive_item = drive_item_query.find_deliverable(params[:id])
    return if @drive_item.present?

    render_not_found
  end

  def can_access_organization?(organization)
    current_user.system_admin? || current_user.active_membership_for(organization).present?
  end

  def get_extension_from_filename(filename)
    File.extname(filename).delete_prefix(".").downcase
  end

  def normalized_extension
    params[:extension].to_s.delete_prefix(".").downcase.presence
  end

  def normalized_parent_id
    parent_id = params[:parent_id]
    parent_id.present? ? parent_id.to_i : nil
  end

  def replace_trashed_drive_item_id
    params[:replace_trashed_drive_item_id].presence
  end

  def normalized_upload_id
    value = request.headers["X-Upload-ID"].presence || params[:upload_id].presence
    return if value.blank?

    valid_upload_session_id(value)
  end

  def valid_item_type?(item_type)
    item_type == "file" || item_type == "directory"
  end

  def file_item_without_upload?(item_type)
    item_type == "file" && params[:file].nil?
  end

  def directory_item_with_upload?(item_type)
    item_type == "directory" && params[:file].present?
  end

  def validate_parent_id(parent_id, organization: current_organization, not_found_message:, invalid_message:)
    return true if parent_id.blank?

    parent = organization.drive_items.active.find_by(id: parent_id)
    if parent.nil?
      render_api_error(:invalid_parent, not_found_message, status: :not_found)
      return false
    end

    unless parent.directory?
      render_api_error(:invalid_parent, invalid_message, status: :unprocessable_content)
      return false
    end

    true
  end

  def lock_active_parent!(parent_id)
    DriveItems::LockPlan.new(organization: current_organization).lock_active_parent!(parent_id)
  end

  def lock_active_parent_with_items!(parent_id, items)
    DriveItems::LockPlan.new(organization: current_organization).lock_active_parent_with_items!(parent_id, items)
  end

  def upload_attempt_for(upload_id)
    client_upload_id = upload_id.presence || request.request_id || SecureRandom.uuid
    attempt = UploadAttempt.find_or_create_by!(organization: current_organization, client_upload_id: client_upload_id) do |new_attempt|
      new_attempt.user = current_user
    end
    merge_upload_attempt_metadata!(attempt, resolution_policy: upload_resolution_policy.as_json)
    attempt
  end

  def upload_resolution_policy
    @upload_resolution_policy ||= UploadResolutionPolicy.from_params(params, default_item_key: normalized_upload_id)
  end

  def valid_upload_resolution_policy?(upload_id)
    @upload_resolution_policy = UploadResolutionPolicy.from_params(params, default_item_key: upload_id)
    true
  rescue UploadResolutionPolicy::InvalidPolicy => error
    render_api_error(:invalid_upload_policy, error.message, status: :unprocessable_content)
    false
  end

  def merge_upload_attempt_metadata!(attempt, patch)
    metadata = (attempt.metadata || {}).deep_dup
    metadata.deep_merge!(patch.stringify_keys)
    attempt.update!(metadata:)
  end

  def render_completed_upload_attempt(upload_attempt)
    return false unless upload_attempt.state_name == :completed && upload_attempt.drive_item.present?

    @drive_item = upload_attempt.drive_item
    render json: drive_item_json(@drive_item), status: :ok
    true
  end

  def retry_upload_attempt!(upload_attempt)
    if %i[committed publishing].include?(upload_attempt.state_name)
      UploadAttempts::RecoveryService.new(upload_attempt:).call
    else
      # 同時に届いた再試行の一方が再開した直後に、もう一方が失敗扱いへ戻さないよう、判定から再開までを1つの lock で行う。
      upload_attempt.with_lock do
        UploadAttempts::RecoveryService.new(upload_attempt:).call if upload_attempt.stalled?
        if UploadAttempt.allowed_transition?(upload_attempt.state_name, :restart_upload)
          upload_attempt.transition!(:restart_upload)
        end
      end
    end
  end

  # 応答を返した後も「処理中」のまま残ると、同じ upload ID の再試行が拒否され続ける。
  def fail_interrupted_upload!(upload_attempt)
    event = UploadAttempt::INTERRUPTIBLE_STATES[upload_attempt&.state_name]
    transition_if_allowed(upload_attempt, event) if event
  end

  def transition_if_allowed(upload_attempt, event, reason: nil)
    upload_attempt.reload if upload_attempt.persisted? && upload_attempt.changed?
    return unless UploadAttempt.allowed_transition?(upload_attempt.state_name, event)

    upload_attempt.transition!(event, reason:)
  end

  def transition_upload_attempt_or_processing(upload_attempt, event)
    upload_attempt.transition!(event)
    true
  rescue UploadAttempt::InvalidTransition
    upload_attempt.reload
    render_processing_upload_attempt(upload_attempt)
    false
  end

  def render_processing_upload_attempt(upload_attempt)
    return false if upload_attempt.state_name == :received

    render_api_error(
      :upload_in_progress,
      "同じアップロードを処理中です",
      status: :conflict,
      details: { upload_state: upload_attempt.state }
    )
    true
  end

  def duplicate_active_item?(organization: current_organization, parent_id:, name:, extension:, excluding_id: nil)
    name_conflict(organization:, parent_id:, name:, extension:, excluding_id:).conflict?
  end

  def active_drive_items_for_bulk
    current_organization.drive_items.active.where(id: bulk_drive_item_ids)
  end

  def deleted_drive_items_for_bulk
    current_organization.drive_items.deleted.where(id: bulk_drive_item_ids)
  end

  def bulk_drive_item_ids
    Array(params[:drive_item_ids].presence || params[:ids]).map(&:to_i)
  end

  def restore_resolution_items
    Array(params[:items]).filter_map do |item|
      next unless item.respond_to?(:permit)

      permitted = item.permit(
        :item_id,
        :resolution,
        :destination_parent_id,
        :expected_name,
        :expected_existing_item_id
      )
      permitted.to_h.symbolize_keys
    end
  end

  def restore_preview_json(drive_items, items)
    resolutions = items.index_by { |item| item.fetch(:item_id).to_i }
    DriveItems::RestorePreviewService.new(
      organization: current_organization,
      drive_items: drive_items,
      resolutions: resolutions
    ).as_json
  end

  def restore_with_resolutions!(items)
    result = DriveItems::RestoreResolutionService.new(
      organization: current_organization,
      actor_user: current_user,
      items: items,
      confirmation_token: params[:confirmation_token]
    ).call
    unless result.success?
      if result.preview.present?
        render_api_error(
          :restore_state_changed,
          result.message,
          status: result.status,
          details: result.preview
        )
      else
        render_api_error(error_code_for_status(result.status), result.message, status: result.status)
      end
      return
    end

    result.items.each do |drive_item|
      record_drive_item_event!("drive_item.restored", drive_item, changes: { deleted_at: [ drive_item.deleted_at, nil ] })
    end
    render json: { message: result.message, restored_item_ids: result.items.map(&:id) }
  end

  def apply_drive_item_search(items, query)
    pattern = "%#{ActiveRecord::Base.sanitize_sql_like(query.downcase)}%"
    items.joins("LEFT JOIN users owner_users ON owner_users.id = drive_items.owner_user_id").where(
      "LOWER(drive_items.name) LIKE :pattern OR " \
      "LOWER(COALESCE(drive_items.extension, '')) LIKE :pattern OR " \
      "LOWER(COALESCE(owner_users.display_name, owner_users.name, '')) LIKE :pattern",
      pattern: pattern
    )
  end

  def drive_item_query
    @drive_item_query ||= DriveItems::Query.new(organization: current_organization)
  end

  # 一覧で1件ずつタグを読まないように、まとめて読み込む。
  def preload_tags(items)
    items.to_a.tap do |records|
      ActiveRecord::Associations::Preloader.new(records: records, associations: { visible_drive_item_tags: :tag }).call
    end
  end

  def tags_json(drive_item)
    drive_item.visible_drive_item_tags.sort_by { |assignment| [ assignment.tag.normalized_name, assignment.tag_id ] }
      .map { |assignment| { id: assignment.tag_id, name: assignment.tag.name, source: assignment.source } }
  end

  def active_drive_items_json(items)
    records = preload_tags(items)
    pending = AiMaterials::CollectionReview.pending_drive_item_ids(
      current_organization.id, records.select(&:file?).map(&:id)
    )
    records.map do |item|
      data = drive_item_json(item)
      data[:ai_collection_pending] = true if pending.include?(item.id)
      data
    end
  end

  def drive_item_json(drive_item, include_breadcrumbs: false)
    data = {
      id: drive_item.id,
      organization_id: drive_item.organization_id,
      parent_id: drive_item.parent_id,
      parent_name: drive_item.parent&.name,
      name: drive_item.name,
      item_type: drive_item.item_type,
      extension: drive_item.extension,
      content_type: drive_item.content_type,
      file_size: drive_item.file_size,
      owner_user_id: drive_item.owner_user_id,
      owner_display_name: drive_item.owner_user&.safe_display_name,
      deleted_at: drive_item.deleted_at,
      created_at: drive_item.created_at,
      updated_at: drive_item.updated_at,
      tags: tags_json(drive_item)
    }
    data[:breadcrumbs] = breadcrumbs_for(drive_item) if include_breadcrumbs
    data
  end

  def breadcrumbs_for(drive_item)
    ancestors = []
    current = drive_item

    while current.present?
      return root_breadcrumbs if current.deleted_at.present?
      return root_breadcrumbs if current.organization_id != current_organization.id
      ancestors.unshift({ id: current.id, name: current.name })
      current = current.parent
    end

    root_breadcrumbs + ancestors
  end

  def root_breadcrumbs
    [ { id: nil, name: "ドライブ" } ]
  end

  def move_destination_organization(parent_id)
    if params[:destination_organization_id].present?
      organization = Organization.find_by(id: params[:destination_organization_id])
      unless organization && can_access_organization?(organization)
        render_not_found
        return
      end
      return organization
    end

    return current_organization if parent_id.blank?

    parent = DriveItem.active.directory.find_by(id: parent_id)
    unless parent && can_access_organization?(parent.organization)
      render_api_error(:invalid_parent, "指定された移動先フォルダが見つかりません", status: :not_found)
      return
    end

    parent.organization
  end

  def assign_parent_for_move!(drive_item, parent_id, destination_organization:)
    return false if invalid_move_target?(drive_item, parent_id)
    return true if parent_id.blank? && drive_item.parent_id.nil?

    return false unless validate_parent_id(
      parent_id,
      organization: destination_organization,
      not_found_message: "指定された移動先フォルダが見つかりません",
      invalid_message: "移動先にはフォルダーを指定してください"
    )

    drive_item.parent_id = parent_id
    true
  end

  def invalid_move_target?(drive_item, parent_id)
    if parent_id.present? && parent_id.to_i == drive_item.id
      render_invalid_move("自分自身へ移動できません")
      return true
    end

    if drive_item.parent_id == parent_id
      render_invalid_move("同じ場所へは移動できません")
      return true
    end

    if parent_id.present? && drive_item.directory? && descendant_id?(drive_item, parent_id.to_i)
      render_invalid_move("フォルダーを自身の配下へ移動できません")
      return true
    end

    false
  end

  def descendant_id?(drive_item, parent_id)
    current = DriveItem.active.find_by(id: parent_id)
    while current.present?
      return true if current.parent_id == drive_item.id

      current = current.parent
    end
    false
  end

  def move_drive_item_tree!(drive_item, destination_organization)
    ActiveRecord::Base.transaction do
      descendants = drive_item.directory? ? DriveItems::TreeCollector.new(root: drive_item).call.drop(1) : []
      # 組織をまたぐ移動は、移動先の使用量を増やす。同じ組織の中の移動では変わらない。
      if drive_item.organization_id != destination_organization.id
        ensure_mp3_policy_for_transfer!([ drive_item, *descendants ], destination_organization)
        bytes = [ drive_item, *descendants ].sum { |item| item.file? && item.purged_at.nil? ? item.file_size.to_i : 0 }
        DriveItems::StorageQuota.new(destination_organization).reserve!(bytes) if bytes.positive?
        detach_tags_for_transfer!([ drive_item, *descendants ])
      end
      drive_item.organization = destination_organization
      drive_item.save!
      if descendants.any?
        DriveItem
          .where(id: descendants.map(&:id))
          .update_all(organization_id: destination_organization.id, updated_at: Time.current)
      end
    end
    drive_item.reload
    true
  rescue ActiveRecord::RecordInvalid => error
    render_validation_failed(error.record)
    false
  rescue DriveItems::StorageQuota::Exceeded => error
    render_storage_limit(error)
    false
  rescue Mp3RequiredError
    render_api_error(:mp3_upload_required, "移動先の組織ではWAVを保存できません。", status: :unprocessable_content)
    false
  rescue UnreadableFileError
    render_api_error(:storage_file_unreadable, "ファイルの内容を確認できないため、この組織へは移動できません", status: :unprocessable_content)
    false
  rescue DriveItems::TreeCollector::OrganizationBoundaryError
    render_api_error(:validation_failed, "フォルダ配下に別組織の項目が含まれています", status: :unprocessable_content)
    false
  end

  # 組織をまたぐ移動は移動先への新しい保存にあたるので、アップロードと同じ条件で確かめる。
  # 保存済みの content_type は判定の方法が違うので使わず、実データの先頭を読む。
  # 移動の後に復元できるため、ゴミ箱のファイルも対象にする。実データを確かめられないファイルは通さない。
  def ensure_mp3_policy_for_transfer!(items, destination_organization)
    return unless destination_organization.ai_usage_policy.force_mp3_uploads?

    blocked = items.any? do |item|
      item.file? && item.purged_at.nil? && AiMaterials::AudioSource.mp3_required?(item.extension, item.absolute_storage_path)
    end
    raise Mp3RequiredError if blocked
  rescue SystemCallError => error
    Rails.logger.error("[drive_items.move] failed to read storage error=#{error.class}")
    raise UnreadableFileError
  end

  # タグは組織のものなので、別の組織へ移すファイルからは外す。移動先に元の組織のタグ名を持ち込まないため。
  # 並行する付与が消した後に入ると複合外部キーで移動が失敗するので、先にファイルの行を保持する。
  def detach_tags_for_transfer!(items)
    ids = items.map(&:id)
    current_organization.drive_items.where(id: ids).order(:id).lock.pluck(:id)
    current_organization.drive_item_tags.where(drive_item_id: ids).delete_all
  end

  def storage_quota
    @storage_quota ||= DriveItems::StorageQuota.new(current_organization)
  end

  # 1ファイルの大きさの上限（payload_too_large）と区別する。同じファイルでも、空きができれば保存できる。
  def render_storage_limit(error)
    render_api_error(DriveItems::StorageQuota::CODE, error.message, status: :unprocessable_content, details: error.details)
  end

  def render_invalid_move(message)
    render_api_error(:validation_failed, message, status: :unprocessable_content)
    false
  end

  def render_duplicate_name(name, organization: current_organization, parent_id: nil, extension: nil)
    details = name_conflict(organization:, parent_id:, name:, extension:).details
    render_api_error(
      details[:code],
      details[:message],
      status: :conflict,
      details: details.except(:code, :message)
    )
  end

  def render_upload_unique_conflict(error, name:, parent_id:, extension:, upload_attempt:)
    conflict = UploadAttempt.conflict_for_constraint(unique_constraint_name(error))
    case conflict
    when :active_name
      transition_if_allowed(upload_attempt, :commit_blocked, reason: :duplicate_name)
      render_name_conflict(name, parent_id:, extension:)
    else
      raise error
    end
  end

  def unique_constraint_name(error)
    error.cause&.result&.error_field(PG::Result::PG_DIAG_CONSTRAINT_NAME)
  end

  def compensate_unpublished_drive_item!(drive_item)
    return unless drive_item&.persisted?

    drive_item.update_columns(
      deleted_at: Time.current,
      purged_at: Time.current,
      storage_key: nil,
      blob_path: nil,
      updated_at: Time.current
    )
  rescue ActiveRecord::ActiveRecordError => error
    Rails.logger.error("[drive_items.create] failed to compensate unpublished record drive_item_id=#{drive_item.id} error=#{error.class}: #{error.message}")
  end

  def error_code_for_status(status)
    case Rack::Utils.status_code(status)
    when 401 then :unauthorized
    when 403 then :forbidden
    when 404 then :not_found
    when 409 then :conflict
    when 413 then :payload_too_large
    when 422 then :validation_failed
    when 500..599 then :internal_error
    else :validation_failed
    end
  end

  def render_name_conflict(name, parent_id: nil, extension: nil)
    render_duplicate_name(name, parent_id:, extension:)
  end

  def update_drive_items!(drive_items)
    ActiveRecord::Base.transaction do
      drive_items.each do |drive_item|
        yield drive_item
      end
    end
  rescue ActiveRecord::RecordInvalid => error
    render_validation_failed(error.record)
  rescue ActiveRecord::ActiveRecordError => error
    Rails.logger.error("[drive_items.bulk] failed error=#{error.class}: #{error.message}")
    render_api_error(:validation_failed, "一括操作に失敗しました", status: :unprocessable_content)
  end

  def save_uploaded_file(uploaded_file, storage_key)
    timed_upload_phase(:storage_duration_ms) do
      DriveItems::StoredFileInspector.copy_upload!(
        uploaded_file: uploaded_file,
        storage_path: DriveItem.storage_root.join(DriveItem.storage_relative_path_for(storage_key)),
        filename: uploaded_file.original_filename,
        storage_key: storage_key
      )
    end
  end

  def replace_target_for_upload(upload_hash)
    replace_target = current_organization.drive_items.find_by(id: replace_trashed_drive_item_id)
    unless replace_target
      if DriveItem.where(id: replace_trashed_drive_item_id).where.not(organization_id: current_organization.id).exists?
        render_not_found
      end
      return nil
    end
    if replace_target.purged_at.present?
      return nil
    end
    if replace_target.deleted_at.blank?
      render_api_error(:replace_target_not_trashed, "置換対象はゴミ箱内にありません", status: :conflict)
      return nil
    end
    unless replace_target.file?
      render_api_error(:replace_target_mismatch, "置換対象がファイルではありません", status: :conflict)
      return nil
    end
    if replace_target.file_hash != upload_hash
      render_api_error(:replace_target_mismatch, "置換対象とアップロードファイルの内容が一致しません", status: :conflict)
      return nil
    end

    replace_target
  end

  def replace_trashed_upload!(stored_file:, upload_hash:, extension:, replace_target:, upload_attempt:)
    old_storage_key = replace_target.effective_storage_key
    committed = false

    begin
      ActiveRecord::Base.transaction do
        upload_attempt.transition!(:start_commit)
        lock_active_parent_with_items!(@drive_item.parent_id, [ replace_target ])
        validate_replace_target_state!(replace_target, upload_hash)
        raise DuplicateNameError if duplicate_active_item?(parent_id: @drive_item.parent_id, name: @drive_item.name, extension:)
        # 置き換えるゴミ箱のファイルは同時に完全削除するので、増える分だけを確かめる。
        growth = stored_file.byte_size - replace_target.file_size.to_i
        storage_quota.reserve!(growth) if growth.positive?
        @drive_item.storage_key = stored_file.storage_key
        @drive_item.extension = extension
        @drive_item.file_hash = stored_file.sha256
        @drive_item.file_size = stored_file.byte_size
        @drive_item.content_type = stored_file.content_type
        @drive_item.save!

        replace_target.update!(
          purged_at: Time.current,
          purged_by_user: current_user,
          trash_batch_id: nil,
          trashed_by_ancestor_id: nil,
          storage_key: nil,
          blob_path: nil
        )
        upload_attempt.update!(drive_item: @drive_item)
        upload_attempt.transition!(:commit_succeeded)
      end
      committed = true

      upload_attempt.transition!(:start_publish)
      stored_file.publish!
      upload_attempt.transition!(:publish_succeeded)
      record_drive_item_event!("drive_item.replaced_from_trash", @drive_item, metadata: {
        source: "trash_duplicate_invalid_parent_resolution",
        old_drive_item_id: replace_target.id,
        new_drive_item_id: @drive_item.id,
        original_name: replace_target.filename
      })
      cleanup_replaced_storage!(old_storage_key, replace_target.id)
      render json: drive_item_json(@drive_item), status: :created
    rescue DriveItems::StorageQuota::Exceeded => error
      transition_if_allowed(upload_attempt, :commit_blocked, reason: :storage_limit)
      render_storage_limit(error)
    rescue DuplicateNameError
      transition_if_allowed(upload_attempt, :commit_blocked, reason: :duplicate_name)
      render_name_conflict(@drive_item.name, parent_id: @drive_item.parent_id, extension:)
    rescue ActiveRecord::RecordNotFound
      transition_if_allowed(upload_attempt, :commit_blocked, reason: :invalid_parent)
      render_api_error(:invalid_parent, "指定された親フォルダが見つかりません", status: :not_found)
    rescue ActiveRecord::RecordNotUnique => error
      render_upload_unique_conflict(error, name: @drive_item.name, parent_id: @drive_item.parent_id, extension:, upload_attempt:)
    rescue ReplaceTargetPurgedError
      commit_new_upload_after_replace_target_gone!(stored_file:, upload_hash:, extension:, upload_attempt:)
    rescue ActiveRecord::RecordInvalid => error
      transition_if_allowed(upload_attempt, :commit_failed)
      render_validation_failed(error.record)
    rescue ActiveRecord::ActiveRecordError => error
      transition_if_allowed(upload_attempt, :commit_failed)
      Rails.logger.error("[drive_items.replace_trashed] failed error=#{error.class}: #{error.message}")
      render_api_error(:validation_failed, "ファイルを保存できませんでした", status: :unprocessable_content)
    rescue SystemCallError => error
      transition_if_allowed(upload_attempt, :publish_failed)
      compensate_unpublished_drive_item!(@drive_item) if committed
      Rails.logger.error("[drive_items.replace_trashed] failed to publish storage error=#{error.class}: #{error.message}")
      render_api_error(:storage_publish_failed, "ファイルを確定できませんでした", status: :internal_server_error)
    ensure
      stored_file.cleanup_temporary!
    end
  end

  def validate_replace_target_state!(replace_target, upload_hash)
    raise ActiveRecord::RecordNotFound unless replace_target.organization_id == current_organization.id
    if replace_target.purged_at.present?
      raise ReplaceTargetPurgedError
    end
    if replace_target.deleted_at.blank?
      raise ActiveRecord::RecordInvalid.new(replace_target.tap { |item| item.errors.add(:base, "置換対象はゴミ箱内にありません") })
    end
    if !replace_target.file? || replace_target.file_hash != upload_hash
      raise ActiveRecord::RecordInvalid.new(replace_target.tap { |item| item.errors.add(:base, "置換対象とアップロードファイルの内容が一致しません") })
    end
  end

  def commit_new_upload_after_replace_target_gone!(stored_file:, upload_hash:, extension:, upload_attempt:)
    ActiveRecord::Base.transaction do
      upload_attempt.transition!(:start_commit)
      lock_active_parent!(@drive_item.parent_id)
      raise DuplicateNameError if duplicate_active_item?(parent_id: @drive_item.parent_id, name: @drive_item.name, extension:)
      storage_quota.reserve!(stored_file.byte_size)
      @drive_item.storage_key = stored_file.storage_key
      @drive_item.extension = extension
      @drive_item.file_hash = stored_file.sha256
      @drive_item.file_size = stored_file.byte_size
      @drive_item.content_type = stored_file.content_type
      @drive_item.save!
      upload_attempt.update!(drive_item: @drive_item)
      upload_attempt.transition!(:commit_succeeded)
    end

    upload_attempt.transition!(:start_publish)
    stored_file.publish!
    upload_attempt.transition!(:publish_succeeded)
    record_drive_item_event!("drive_item.created", @drive_item, metadata: {
      source: "replace_target_purged_upload_as_new",
      requested_replace_trashed_drive_item_id: replace_trashed_drive_item_id
    })
    render json: drive_item_json(@drive_item), status: :created
  rescue DriveItems::StorageQuota::Exceeded => error
    transition_if_allowed(upload_attempt, :commit_blocked, reason: :storage_limit)
    render_storage_limit(error)
  rescue DuplicateNameError
    transition_if_allowed(upload_attempt, :commit_blocked, reason: :duplicate_name)
    render_name_conflict(@drive_item.name, parent_id: @drive_item.parent_id, extension:)
  rescue ActiveRecord::RecordNotFound
    transition_if_allowed(upload_attempt, :commit_blocked, reason: :invalid_parent)
    render_api_error(:invalid_parent, "指定された親フォルダが見つかりません", status: :not_found)
  rescue ActiveRecord::RecordNotUnique => error
    render_upload_unique_conflict(error, name: @drive_item.name, parent_id: @drive_item.parent_id, extension:, upload_attempt:)
  rescue ActiveRecord::RecordInvalid => error
    transition_if_allowed(upload_attempt, :commit_failed)
    render_validation_failed(error.record)
  rescue SystemCallError => error
    transition_if_allowed(upload_attempt, :publish_failed)
    compensate_unpublished_drive_item!(@drive_item)
    Rails.logger.error("[drive_items.replace_trashed] fallback publish failed error=#{error.class}: #{error.message}")
    render_api_error(:storage_publish_failed, "ファイルを確定できませんでした", status: :internal_server_error)
  end

  def cleanup_replaced_storage!(storage_key, purged_drive_item_id)
    return if storage_key.blank?
    return unless DriveItem.valid_storage_key?(storage_key)
    return if DriveItem.not_purged.where(storage_key: storage_key).where.not(id: purged_drive_item_id).exists?
    return if DriveItem.not_purged.where(blob_path: DriveItem.storage_relative_path_for(storage_key)).where.not(id: purged_drive_item_id).exists?

    cleanup_uploaded_file!(storage_key)
  rescue StandardError => error
    Rails.logger.error("[drive_items.replace_trashed] cleanup failed drive_item_id=#{purged_drive_item_id} error=#{error.class}: #{error.message}")
  end

  def observe_upload_request
    unless params[:item_type] == "file"
      yield
      return
    end

    @upload_timings = Hash.new(0.0)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    upload_session_id = valid_upload_session_id(request.headers["X-Upload-Session-ID"]) || SecureRandom.uuid
    sql_callback = lambda do |_name, started_at, finished_at, _id, payload|
      @upload_timings[:database_duration_ms] += (finished_at - started_at) * 1000 unless payload[:name] == "SCHEMA"
    end
    ActiveSupport::Notifications.subscribed(sql_callback, "sql.active_record") { yield }
  ensure
    if started
      Rails.logger.info({
        event: response&.successful? ? "upload_completed" : "upload_failed",
        upload_session_id: upload_session_id,
        request_id: request.request_id,
        organization_id: current_organization&.id,
        user_id: current_user&.id,
        drive_item_id: @drive_item&.persisted? ? @drive_item.id : nil,
        size_bytes: params[:file]&.size,
        status: response&.status,
        controller_duration_ms: elapsed_upload_ms(started),
        database_duration_ms: @upload_timings&.fetch(:database_duration_ms, 0)&.round,
        storage_duration_ms: @upload_timings&.fetch(:storage_duration_ms, 0)&.round,
        hash_duration_ms: @upload_timings&.fetch(:hash_duration_ms, 0)&.round,
        created_at: Time.current.iso8601
      }.to_json)
    end
  end

  def timed_upload_phase(name)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
  ensure
    @upload_timings[name] += elapsed_upload_ms(started) if @upload_timings
  end

  def elapsed_upload_ms(started)
    (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
  end

  def valid_upload_session_id(value)
    value.to_s.downcase.presence if value.to_s.match?(/\A[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/i)
  end

  def name_conflict(organization: current_organization, parent_id:, name:, extension:, excluding_id: nil)
    DriveItems::NameConflict.new(organization:, parent_id:, name:, extension:, excluding_id:)
  end

  def restore_drive_item!(drive_item)
    service = DriveItems::RestoreService.new(drive_item:)
    restore_target = service.restore_target
    return unless validate_parent_id(restore_target.parent_id, not_found_message: "復元先フォルダが見つかりません", invalid_message: "復元先にはディレクトリを指定してください")

    conflicts = DriveItems::RestoreConflictService.new(
      organization: current_organization,
      restore_target:,
      restore_items: service.restore_items
    ).as_json
    if conflicts.any?
      render_api_error(
        :restore_conflict,
        "復元先に競合する項目があります",
        status: :conflict,
        details: { conflicts: }
      )
      return
    end

    before = restore_target.deleted_at
    result = service.call
    unless result.success?
      render_api_error(error_code_for_status(result.status), result.message, status: result.status)
      return
    end

    record_drive_item_event!("drive_item.restored", result.restore_target, changes: { deleted_at: [ before, nil ] })
    result.restore_target.reload
  end

  def build_storage_key(extension)
    suffix = extension.present? ? ".#{extension}" : ""
    "#{SecureRandom.uuid}#{suffix}"
  end

  def cleanup_uploaded_file!(storage_key)
    safe_storage_key = storage_key.to_s
    return unless DriveItem.valid_storage_key?(safe_storage_key)

    FileUtils.rm_f(DriveItem.storage_root.join("drive_items", safe_storage_key))
  end

  def upload_too_large?(uploaded_file)
    uploaded_file.size.to_i > Rails.configuration.x.max_upload_size_bytes
  end

  def deliver_drive_item(action)
    result = DriveItems::DeliveryService.new(
      drive_item: @drive_item,
      current_user: current_user,
      request: request,
      action: action
    ).call

    unless result.success?
      render_api_error(error_code_for_status(result.status), result.error_message, status: result.status)
      return
    end

    result.headers.each do |key, value|
      response.headers[key] = value
    end

    head result.status
  end

  def deliver_thumbnail
    service = MediaPreviews::DeliveryService.new(
      drive_item: @drive_item,
      current_user: current_user,
      request: request
    )
    response.headers["ETag"] = %Q("#{service.etag}")
    response.headers["Cache-Control"] = "private, max-age=86400"
    return head :not_modified if request.fresh?(response)

    result = service.call
    unless result.success?
      code = result.status == :unsupported_media_type ? :unsupported_media_type : error_code_for_status(result.status)
      render_api_error(code, result.error_message, status: result.status)
      return
    end

    result.headers.each { |key, value| response.headers[key] = value }
    head result.status
  end

  def render_not_found
    render_api_error(:not_found, "指定されたファイルが見つかりません", status: :not_found)
  end

  def record_bulk_download_access!(drive_items)
    DriveItemAccessLogs::BulkRecorder.new(
      organization: current_organization,
      drive_items: drive_items,
      action: :bulk_download,
      request: request,
      user: current_user,
      metadata: { client_type: "web" }
    ).call
  end

  def download_folder
    result = DriveItems::BulkDownloadService.new(
      organization: current_organization,
      drive_items: [ @drive_item ],
      filename: "#{@drive_item.name}.zip"
    ).call

    unless result.success?
      render_api_error(error_code_for_status(result.status), result.error_message, status: result.status)
      return
    end

    audit_result = DriveItemAccessLogs::Recorder.new(
      organization: current_organization,
      user: current_user,
      drive_item: @drive_item,
      action: :download_folder,
      request: request,
      metadata: archive_metadata(result)
    ).call
    unless audit_result.success?
      result.cleanup!
      render_api_error(:service_unavailable, audit_result.error_message, status: :service_unavailable)
      return
    end

    record_operation!(
      operation_type: "drive_item.download_folder",
      target: @drive_item,
      # 操作履歴はアクセス履歴より長く残ることがあるため、公開範囲の判定に使う権限をこちらにも保存する。
      metadata: archive_metadata(result).merge(actor_system_admin: current_user.system_admin?)
    )

    send_zip_file(result)
  rescue StandardError => error
    result&.cleanup!
    record_archive_delivery_failure!(error, operation: "download_folder")
    Rails.logger.error("[drive_items.folder_download] failed request_id=#{request.request_id} error=#{error.class}: #{error.message}")
    return if performed?

    render_api_error(:internal_server_error, "ZIPファイルを送信できませんでした", status: :internal_server_error)
  end

  def archive_metadata(result)
    {
      file_count: result.file_count,
      directory_count: result.directory_count,
      total_size: result.total_size
    }
  end

  def record_archive_delivery_failure!(error, operation:)
    SystemEvents::Recorder.record!(
      event_type: "storage.archive_delivery_failed",
      severity: "error",
      source: "storage",
      organization: current_organization,
      related_user: current_user,
      target: @drive_item,
      request: request,
      error: error,
      metadata: { operation: operation }
    )
  end

  def send_zip_file(result)
    response.headers["Content-Type"] = DriveItems::BulkDownloadService::ZIP_CONTENT_TYPE
    response.headers["Content-Disposition"] =
      ActionDispatch::Http::ContentDisposition.format(
        disposition: "attachment",
        filename: result.filename
      )
    response.headers["Content-Length"] = result.zip_size.to_s
    self.response_body = TemporaryFileBody.new(result)
  end

  def record_drive_item_event!(action, drive_item, changes: {}, metadata: {})
    record_operation!(
      operation_type: action,
      target: drive_item,
      organization: current_organization,
      changes: changes,
      metadata: metadata.merge(
        item_type: drive_item.item_type,
        name: drive_item.name,
        parent_id: drive_item.parent_id
      )
    )
  end

  def record_bulk_drive_item_event!(action, metadata = {})
    record_operation!(
      operation_type: action,
      organization: current_organization,
      metadata: metadata.merge(
        drive_item_ids: bulk_drive_item_ids
      )
    )
  end

  def changed_values(before, after)
    before.each_with_object({}) do |(key, old_value), changes|
      new_value = after[key]
      changes[key] = [ old_value, new_value ] if old_value != new_value
    end
  end

  class TemporaryFileBody
    def initialize(result)
      @result = result
    end

    def each
      @result.each_chunk { |chunk| yield chunk }
    end

    def close
      @result.cleanup!
    end
  end
end
