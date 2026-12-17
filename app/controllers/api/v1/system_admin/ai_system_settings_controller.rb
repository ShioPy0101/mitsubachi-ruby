# AI素材整理のシステム共通設定（元音声の最大サイズ）。固定の制約は表示だけする。
# 変更は ai_audit_events に残す（組織を持たない行）。
class Api::V1::SystemAdmin::AiSystemSettingsController < Api::V1::SystemAdmin::BaseController
  AUDIT_OPERATION = "ai_system_settings"

  rescue_from ActiveRecord::StaleObjectError, with: -> {
    render_api_error(:stale_settings, "ほかの管理者が先に変更しました。再読み込みしてください", status: :conflict)
  }

  def show
    response.headers["Cache-Control"] = "private, no-store"
    render json: payload(AiSystemSetting.current)
  end

  def update
    body = request.request_parameters
    value, lock_version = body.values_at("max_source_bytes", "lock_version")
    unless value.is_a?(Integer) && lock_version.is_a?(Integer)
      return render_api_error(:invalid_settings, "設定を確認してください", status: :unprocessable_content)
    end

    setting = AiSystemSetting.find_or_create_by!(singleton: true) do |record|
      record.max_source_bytes = AiMaterials::Limits::DEFAULT_SOURCE_BYTES
    end
    setting.assign_attributes(max_source_bytes: value, lock_version: lock_version)
    changes = setting.changes.except("lock_version")
    unless setting.save
      return render_api_error(:invalid_settings, "元音声の最大サイズは1 MB以上500 MB以下で指定してください", status: :unprocessable_content)
    end

    if changes.any?
      AiAuditEvent.create!(actor_user: current_user, event: "system_settings_updated", operation: AUDIT_OPERATION,
        details: { changes: changes })
    end
    render json: payload(setting)
  rescue ActiveRecord::RecordNotUnique
    raise ActiveRecord::StaleObjectError
  end

  private

  def payload(setting)
    range = AiMaterials::Limits::SOURCE_BYTES_RANGE
    {
      data: setting.settings_json,
      ranges: { max_source_bytes: { minimum: range.min, maximum: range.max } },
      # コードで固定している制約。変更はデプロイで行う。
      fixed: AiMaterials::Limits.for_client.except(:max_source_bytes)
    }
  end
end
