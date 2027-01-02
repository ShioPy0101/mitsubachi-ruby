require "test_helper"
require "digest"
require "fileutils"

class ExternalSharesApiTest < ActionDispatch::IntegrationTest
  setup do
    @user = users(:one)
    @drive_item = drive_items(:child_file)
    @storage_key = "external-share-#{SecureRandom.uuid}.pdf"
    FileUtils.mkdir_p(DriveItem.storage_root.join("drive_items"))
    @drive_item.update_columns(
      storage_key: @storage_key,
      blob_path: DriveItem.storage_relative_path_for(@storage_key),
      file_hash: Digest::SHA256.hexdigest(pdf_payload),
      file_size: pdf_payload.bytesize,
      content_type: "application/pdf"
    )
    File.binwrite(@drive_item.absolute_storage_path, pdf_payload)
  end

  teardown do
    FileUtils.rm_f(@drive_item.absolute_storage_path)
  end

  test "作成レスポンスだけが共有URLを返す" do
    sign_in_with_magic_link @user

    get api_v1_me_url
    assert_response :ok
    assert_equal @user.id, response.parsed_body.dig("data", "id")

    post api_v1_external_shares_url, params: {
      external_share: {
        name: "公開",
        drive_item_ids: [ @drive_item.id ],
        folder_share_mode: "snapshot",
        allow_download: true,
        allow_bulk_download: false
      }
    }

    assert_response :created
    body = JSON.parse(response.body)
    assert_match(%r{/share/}, body.fetch("share_url"))
    assert_nil body["generated_password"]

    get api_v1_me_url
    assert_response :ok
    assert_equal @user.id, response.parsed_body.dig("data", "id")

    get api_v1_external_shares_url
    assert_response :ok
    assert_nil JSON.parse(response.body).first["share_url"]

    get api_v1_external_share_url(body.fetch("id"))
    assert_response :ok
    detail = JSON.parse(response.body)
    assert_nil detail["share_url"]
    assert_nil detail["raw_token"]
    assert_nil detail["generated_password"]
  end

  test "organization URLでは所属organizationのアイテムだけ外部公開できる" do
    sign_in_with_magic_link @user

    post api_v1_organization_external_shares_url(@user.organization), params: {
      external_share: {
        name: "組織URL公開",
        drive_item_ids: [ @drive_item.id ],
        folder_share_mode: "snapshot"
      }
    }

    assert_response :created
    share = ExternalShare.find(response.parsed_body.fetch("id"))
    assert_equal @user.organization, share.organization

    post api_v1_organization_external_shares_url(@user.organization), params: {
      external_share: {
        name: "別組織アイテム公開",
        drive_item_ids: [ drive_items(:two).id ],
        folder_share_mode: "snapshot"
      }
    }

    assert_response :not_found
  end

  test "organization IDなしでも所属先のドライブアイテムを外部公開できる" do
    @user.organization_memberships.create!(
      organization: organizations(:two),
      role: :member,
      status: :active
    )
    sign_in_with_magic_link @user

    post api_v1_external_shares_url, params: {
      external_share: {
        name: "ドライブ公開",
        drive_item_ids: [ drive_items(:two).id ],
        folder_share_mode: "snapshot"
      }
    }

    assert_response :created
    share = ExternalShare.find(response.parsed_body.fetch("id"))
    assert_equal organizations(:two), share.organization
    assert_equal [ drive_items(:two).id ], share.drive_items.pluck(:id)
  end

  test "organization IDなしの外部公開でも未所属organizationのアイテムは公開できない" do
    sign_in_with_magic_link @user

    post api_v1_external_shares_url, params: {
      external_share: {
        name: "未所属アイテム公開",
        drive_item_ids: [ drive_items(:two).id ],
        folder_share_mode: "snapshot"
      }
    }

    assert_response :not_found
    assert_equal "not_found", response.parsed_body.dig("error", "code")
  end

  test "未所属organizationの外部公開一覧は404" do
    sign_in_with_magic_link @user

    get api_v1_organization_external_shares_url(organizations(:two))

    assert_response :not_found
  end

  test "パスワード保護ありの作成レスポンスだけが生成パスワードを返す" do
    sign_in_with_magic_link @user

    post api_v1_external_shares_url, params: {
      external_share: {
        name: "公開",
        drive_item_ids: [ @drive_item.id ],
        folder_share_mode: "snapshot",
        password_protected: true
      }
    }

    assert_response :created
    body = JSON.parse(response.body)
    generated_password = body.fetch("generated_password")
    assert_match(/\A[ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789]{16}\z/, generated_password)

    share = ExternalShare.find(body.fetch("id"))
    assert_not_equal generated_password, share.password_digest
    assert share.authenticate(generated_password)

    get api_v1_external_shares_url
    assert_response :ok
    assert_nil JSON.parse(response.body).first["generated_password"]

    get api_v1_external_share_url(share)
    assert_response :ok
    assert_nil JSON.parse(response.body)["generated_password"]
  end

  test "作成リクエストはログイン必須" do
    post api_v1_external_shares_url, params: {
      external_share: {
        name: "公開",
        drive_item_ids: [ @drive_item.id ],
        folder_share_mode: "snapshot"
      }
    }

    assert_response :unauthorized
  end

  test "パスワード解除前に共有内容を返さない" do
    raw_token, = create_share!(password_protected: true)

    get "/api/v1/public/shares/#{raw_token}"

    assert_response :ok
    assert_equal({ "password_required" => true }, JSON.parse(response.body))
    assert_no_match @drive_item.name, response.body
  end

  test "正しいパスワードで解除でき間違ったパスワードでは解除できない" do
    raw_token, generated_password = create_share!(password_protected: true)

    post "/api/v1/public/shares/#{raw_token}/unlock", params: { password: "wrong-password" }
    assert_response :unauthorized
    assert_equal "invalid_share_password", response.parsed_body.dig("error", "code")
    assert_equal "パスワードが正しくありません", response.parsed_body.dig("error", "message")

    post "/api/v1/public/shares/#{raw_token}/unlock", params: { password: generated_password }
    assert_response :ok
    assert_equal true, response.parsed_body.fetch("unlocked")

    get "/api/v1/public/shares/#{raw_token}"
    assert_response :ok
    assert_equal @drive_item.filename, response.parsed_body.fetch("items").first.fetch("name")
  end

  test "作成レスポンスで返したパスワードをJSONで送ると解除Cookieを発行して閲覧できる" do
    https!
    raw_token, generated_password = create_share!(password_protected: true)

    post "/api/v1/public/shares/#{raw_token}/unlock",
      params: { password: generated_password }.to_json,
      headers: { "Content-Type" => "application/json", "Accept" => "application/json" }

    assert_response :ok
    assert_equal true, response.parsed_body.fetch("unlocked")
    set_cookie = response.headers.fetch("Set-Cookie")
    assert_match(/(?:^|;\s*)httponly(?:;|$)/i, set_cookie)
    assert_match(/(?:^|;\s*)secure(?:;|$)/i, set_cookie)
    assert_match(/(?:^|;\s*)samesite=lax(?:;|$)/i, set_cookie)

    get "/api/v1/public/shares/#{raw_token}", headers: { "Accept" => "application/json" }
    assert_response :ok
    assert_equal @drive_item.filename, response.parsed_body.fetch("items").first.fetch("name")
  end

  test "期限切れと停止済みはunlockで判別可能な安全コードを返す" do
    raw_token, _generated_password, share = create_share!(password_protected: true, return_share: true)

    share.update_columns(expires_at: 1.minute.ago)
    post "/api/v1/public/shares/#{raw_token}/unlock", params: { password: "anything" }
    assert_response :not_found
    assert_equal "share_expired", response.parsed_body.dig("error", "code")
    assert_equal "この共有リンクは利用できません", response.parsed_body.dig("error", "message")

    share.update_columns(expires_at: nil, revoked_at: Time.current)
    post "/api/v1/public/shares/#{raw_token}/unlock", params: { password: "anything" }
    assert_response :not_found
    assert_equal "share_revoked", response.parsed_body.dig("error", "code")
    assert_equal "この共有リンクは利用できません", response.parsed_body.dig("error", "message")
  end

  test "再発行後は旧パスワードが無効になり新パスワードで解除できる" do
    raw_token, old_password, share = create_share!(password_protected: true, return_share: true)
    sign_in_with_magic_link @user

    post "/api/v1/external_shares/#{share.id}/regenerate_password"
    assert_response :ok
    new_password = response.parsed_body.fetch("generated_password")
    assert_not_equal old_password, new_password
    assert_not_equal new_password, share.reload.password_digest

    post "/api/v1/public/shares/#{raw_token}/unlock", params: { password: old_password }
    assert_response :unauthorized

    post "/api/v1/public/shares/#{raw_token}/unlock", params: { password: new_password }
    assert_response :ok
  end

  test "生成パスワードは操作履歴に保存しない" do
    sign_in_with_magic_link @user

    post api_v1_external_shares_url, params: {
      external_share: {
        name: "公開",
        drive_item_ids: [ @drive_item.id ],
        folder_share_mode: "snapshot",
        password_protected: true
      }
    }

    assert_response :created
    generated_password = response.parsed_body.fetch("generated_password")
    audit_payloads = OperationLog.where(operation_type: "external_share.created").map { |event| event.metadata.to_json }
    assert audit_payloads.present?
    assert audit_payloads.none? { |payload| payload.include?(generated_password) }
  end

  test "ログインなしで有効な共有を閲覧できる" do
    raw_token, = create_share!

    get "/api/v1/public/shares/#{raw_token}"

    assert_response :ok
    body = JSON.parse(response.body)
    assert_equal "公開", body.fetch("name")
    assert_equal @drive_item.filename, body.fetch("items").first.fetch("name")
    assert_equal "private, no-store", response.headers["Cache-Control"]
  end

  test "外部共有のpreviewとdownloadはuserなしのファイルアクセス履歴だけを記録する" do
    raw_token, _password, share = create_share!(return_share: true)

    assert_difference "DriveItemAccessLog.where(actor_kind: 'external_share').count", 2 do
      assert_no_difference "OperationLog.where(operation_type: ['external_share.file_previewed', 'external_share.file_downloaded']).count" do
        get "/api/v1/public/shares/#{raw_token}/items/#{@drive_item.id}/preview"
        assert_response :ok
        get "/api/v1/public/shares/#{raw_token}/items/#{@drive_item.id}/download"
        assert_response :ok
      end
    end

    logs = DriveItemAccessLog.where(external_share: share).order(:id)
    assert_equal %w[preview download], logs.pluck(:action)
    assert logs.all? { |log| log.user_id.nil? }
    assert logs.all? { |log| log.metadata["filename"] == @drive_item.filename }
    assert logs.none? { |log| log.metadata.to_json.include?(raw_token) }

    share.destroy!
    assert logs.reload.all? { |log| log.external_share_id.nil? }
  end

  test "allow_download=falseでは個別ダウンロードできない" do
    raw_token, = create_share!(allow_download: false)

    get "/api/v1/public/shares/#{raw_token}/items/#{@drive_item.id}/download"

    assert_response :not_found
    assert_nil response.headers["X-Accel-Redirect"]
  end

  test "停止済み共有は外部から利用できない" do
    raw_token, = create_share!
    ExternalShare.last.update!(revoked_at: Time.current)

    get "/api/v1/public/shares/#{raw_token}"

    assert_response :not_found
  end

  test "HTMLは外部公開プレビューとしてインライン表示しない" do
    @drive_item.update_columns(extension: "html", content_type: "text/html")
    raw_token, = create_share!

    get "/api/v1/public/shares/#{raw_token}/items/#{@drive_item.id}/preview"

    assert_response :not_found
    assert_nil response.headers["X-Accel-Redirect"]
  end

  test "フォルダ共有は共有ルート直下とサブフォルダ配下だけを一覧できる" do
    raw_token, _share, tree = create_folder_share!

    get "/api/v1/public/shares/#{raw_token}/items"
    assert_response :ok
    assert_equal(
      [ tree.fetch(:allowed).filename, tree.fetch(:child).filename ],
      response.parsed_body.fetch("items").map { |item| item.fetch("name") }
    )

    get "/api/v1/public/shares/#{raw_token}/items", params: { parent_id: tree.fetch(:child).id }
    assert_response :ok
    assert_equal(
      [ tree.fetch(:nested).filename ],
      response.parsed_body.fetch("items").map { |item| item.fetch("name") }
    )
  end

  test "フォルダ共有一覧は共有ルートより上と共有範囲外のparent_idを拒否する" do
    raw_token, _share, tree = create_folder_share!

    [ tree.fetch(:root), tree.fetch(:private_folder), drive_items(:two) ].each do |forbidden_parent|
      get "/api/v1/public/shares/#{raw_token}/items", params: { parent_id: forbidden_parent.id }
      assert_response :not_found
      assert_equal "not_found", response.parsed_body.dig("error", "code")
    end
  end

  test "フォルダ共有の個別取得preview downloadは共有範囲外IDを拒否する" do
    raw_token, _share, tree = create_folder_share!

    [
      tree.fetch(:root),
      tree.fetch(:private_folder),
      tree.fetch(:secret),
      drive_items(:two)
    ].each do |forbidden_item|
      get "/api/v1/public/shares/#{raw_token}/items/#{forbidden_item.id}"
      assert_response :not_found

      get "/api/v1/public/shares/#{raw_token}/items/#{forbidden_item.id}/preview"
      assert_response :not_found

      get "/api/v1/public/shares/#{raw_token}/items/#{forbidden_item.id}/download"
      assert_response :not_found
    end
  end

  test "フォルダ共有DTOは外部公開に必要な情報だけを返す" do
    raw_token, _share, tree = create_folder_share!

    get "/api/v1/public/shares/#{raw_token}/items"

    assert_response :ok
    file_json = response.parsed_body.fetch("items").find do |item|
      item.fetch("id") == tree.fetch(:allowed).id
    end
    assert_equal "file", file_json.fetch("kind")
    assert_equal true, file_json.fetch("previewable")
    assert_equal true, file_json.fetch("downloadable")
    assert_equal tree.fetch(:allowed).file_size, file_json.fetch("size")
    refute_includes file_json.keys, "organization_id"
    refute_includes file_json.keys, "owner_user_id"
    refute_includes file_json.keys, "storage_key"

    folder_json = response.parsed_body.fetch("items").find do |item|
      item.fetch("id") == tree.fetch(:child).id
    end
    assert_equal "folder", folder_json.fetch("kind")
    assert_equal false, folder_json.fetch("previewable")
    assert_equal false, folder_json.fetch("downloadable")
  end

  test "パスワード未解除ではフォルダ一覧を取得できない" do
    raw_token, _generated_password = create_share!(password_protected: true)

    get "/api/v1/public/shares/#{raw_token}/items"

    assert_response :unauthorized
    assert_equal({ "password_required" => true }, response.parsed_body)
  end

  test "download禁止フォルダ共有ではdownload APIとDTOのdownloadableが無効になる" do
    raw_token, _share, tree = create_folder_share!(allow_download: false)

    get "/api/v1/public/shares/#{raw_token}/items"
    assert_response :ok
    file_json = response.parsed_body.fetch("items").find do |item|
      item.fetch("id") == tree.fetch(:allowed).id
    end
    assert_equal false, file_json.fetch("downloadable")

    get "/api/v1/public/shares/#{raw_token}/items/#{tree.fetch(:allowed).id}/download"
    assert_response :not_found
    assert_nil response.headers["X-Accel-Redirect"]
  end

  test "一括ダウンロードは監査記録を残せたときだけ配信する" do
    raw_token, share, = create_folder_share!
    share.update!(allow_bulk_download: true)

    with_failing_bulk_access_log do
      post "/api/v1/public/shares/#{raw_token}/bulk_download"
    end
    assert_response :not_found
    assert_equal "application/json", response.media_type
    assert_equal "not_found", response.parsed_body.dig("error", "code")

    assert_difference "DriveItemAccessLog.where(action: 'bulk_download', external_share: share).count", 2 do
      post "/api/v1/public/shares/#{raw_token}/bulk_download"
    end
    assert_response :ok
    assert_equal "application/zip", response.media_type
  end

  private

  def create_share!(password_protected: false, allow_download: true, return_share: false)
    result = ExternalShares::CreateService.new(
      user: @user,
      params: {
        name: "公開",
        drive_item_ids: [ @drive_item.id ],
        folder_share_mode: "snapshot",
        allow_download: allow_download,
        allow_bulk_download: false,
        password_protected: password_protected
      }
    ).call
    assert result.success?, result.error_message
    values = [ result.raw_token, result.generated_password ]
    values << result.external_share if return_share
    values
  end

  def pdf_payload
    "%PDF-1.4 external share"
  end

  def create_folder_share!(allow_download: true)
    root = @user.organization.drive_items.create!(
      owner_user: @user,
      name: "root",
      item_type: :directory
    )
    shared_folder = @user.organization.drive_items.create!(
      owner_user: @user,
      parent: root,
      name: "shared-folder",
      item_type: :directory
    )
    allowed = create_test_file!(
      parent: shared_folder,
      name: "allowed",
      extension: "txt",
      payload: "allowed"
    )
    child = @user.organization.drive_items.create!(
      owner_user: @user,
      parent: shared_folder,
      name: "child",
      item_type: :directory
    )
    nested = create_test_file!(
      parent: child,
      name: "nested",
      extension: "txt",
      payload: "nested"
    )
    private_folder = @user.organization.drive_items.create!(
      owner_user: @user,
      parent: root,
      name: "private-folder",
      item_type: :directory
    )
    secret = create_test_file!(
      parent: private_folder,
      name: "secret",
      extension: "txt",
      payload: "secret"
    )

    result = ExternalShares::CreateService.new(
      user: @user,
      params: {
        name: "フォルダ公開",
        drive_item_ids: [ shared_folder.id ],
        folder_share_mode: "snapshot",
        allow_download: allow_download,
        allow_bulk_download: false
      }
    ).call
    assert result.success?, result.error_message

    [
      result.raw_token,
      result.external_share,
      {
        root: root,
        shared_folder: shared_folder,
        allowed: allowed,
        child: child,
        nested: nested,
        private_folder: private_folder,
        secret: secret
      }
    ]
  end

  def create_test_file!(parent:, name:, extension:, payload:)
    storage_key = "external-share-#{SecureRandom.uuid}.#{extension}"
    item = @user.organization.drive_items.create!(
      owner_user: @user,
      parent: parent,
      name: name,
      item_type: :file,
      extension: extension,
      storage_key: storage_key,
      blob_path: DriveItem.storage_relative_path_for(storage_key),
      content_type: "text/plain",
      file_hash: Digest::SHA256.hexdigest(payload),
      file_size: payload.bytesize
    )
    File.binwrite(item.absolute_storage_path, payload)
    item
  end
end
