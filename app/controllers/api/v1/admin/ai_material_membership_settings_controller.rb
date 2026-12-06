class Api::V1::Admin::AiMaterialMembershipSettingsController < Api::V1::Admin::BaseController
  FIELD_FLAGS = {
    enabled: "ai_material_management", can_upload: "audio_material_upload",
    can_split: "audio_auto_split", can_analyze: "audio_transcription"
  }.freeze
  before_action :require_ai_provision!

  def show
    settings = membership.ai_material_membership_setting
    render json: { data: serialize(settings) }
  end

  def update
    values = FIELD_FLAGS.keys.index_with { |key| params[key] }.select { |key, _| params.key?(key) }
    unless values.values.all? { |value| [ true, false ].include?(value) }
      return render_api_error(:bad_request, "利用権限には真偽値を指定してください", status: :bad_request)
    end
    unless values.none? { |key, enabled| enabled && !@flags[FIELD_FLAGS.fetch(key)] }
      return render_api_error(:forbidden, "組織に提供されていない機能は許可できません", status: :forbidden)
    end

    result = membership.with_lock do
      settings = membership.ai_material_membership_setting || membership.build_ai_material_membership_setting
      settings.update!(values)
      changes = settings.previous_changes.slice(*FIELD_FLAGS.keys.map(&:to_s))
      if changes.any?
        log = record_operation!(operation_type: "ai_materials.membership_settings_updated", target: membership, changes: changes)
        raise "AI material permissions audit log could not be saved" unless log
      end
      serialize(settings)
    end
    render json: { data: result }
  end

  private

  def require_ai_provision!
    @flags = FeatureFlags::Evaluator.new(organization: current_organization).snapshot(FIELD_FLAGS.values)
    return if @flags["ai_material_management"]

    render_api_error(:forbidden, "組織にAI素材管理が提供されていません", status: :forbidden)
  end

  def membership
    @membership ||= current_organization.organization_memberships.active.find_by!(user_id: params[:user_id])
  end

  def serialize(settings)
    {
      permissions: FIELD_FLAGS.keys.index_with { |field| settings&.public_send(field) || false },
      available: FIELD_FLAGS.transform_values { |flag| @flags.fetch(flag, false) }
    }
  end
end
