# AI素材整理のシステム共通設定。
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
    values = body.slice(*AiMaterials::Limits::SETTING_RANGES.keys.map(&:to_s))
    lock_version = body["lock_version"]
    if body.key?("compression_enabled") && ![ true, false ].include?(body["compression_enabled"])
      return render_api_error(:invalid_settings, "設定を確認してください", status: :unprocessable_content)
    end
    if body.key?("audio_speed") && !valid_audio_speed?(body["audio_speed"])
      return render_api_error(:invalid_settings, "音声速度は1.0〜2.0倍の範囲で指定してください", status: :unprocessable_content)
    end
    unless (values.any? || body.key?("compression_enabled") || body.key?("audio_speed")) && values.values.all?(Integer) && lock_version.is_a?(Integer)
      return render_api_error(:invalid_settings, "設定を確認してください", status: :unprocessable_content)
    end

    values.merge!(body.slice("compression_enabled", "audio_speed"))
    setting = AiSystemSetting.transaction do
      record = AiSystemSetting.find_or_create_by!(singleton: true)
      raise ActiveRecord::StaleObjectError unless record.lock_version == lock_version

      record.assign_attributes(values)
      changes = values.keys.index_with { |key| record.changes[key] }.compact
      record.save!
      if changes.any?
        AiAuditEvent.create!(actor_user: current_user, event: "system_settings_updated", operation: AUDIT_OPERATION,
          details: { changes: changes })
      end
      record
    end
    render json: payload(setting)
  rescue ActiveRecord::RecordInvalid
    render_api_error(:invalid_settings, "設定値を入力できる範囲で指定してください", status: :unprocessable_content)
  rescue ActiveRecord::RecordNotUnique
    raise ActiveRecord::StaleObjectError
  end

  private

  def valid_audio_speed?(value)
    value.is_a?(Numeric) && value.finite? && value.between?(1.0, 2.0) && value.round(2) == value
  end

  def payload(setting)
    {
      data: setting.settings_json,
      ranges: AiMaterials::Limits::SETTING_RANGES.transform_values { |range| { minimum: range.min, maximum: range.max } }
        .merge(audio_speed: { minimum: 1.0, maximum: 2.0 }),
      # 旧画面も更新後の値を表示できるようにする。
      fixed: setting.limits_json.except(:max_source_bytes)
    }
  end
end
