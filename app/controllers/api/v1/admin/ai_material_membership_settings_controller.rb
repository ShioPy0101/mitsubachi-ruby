class Api::V1::Admin::AiMaterialMembershipSettingsController < Api::V1::Admin::BaseController
  FIELDS = %i[enabled can_upload can_split can_analyze].freeze
  before_action :set_available_permissions

  def show
    settings = membership.ai_material_membership_setting
    render json: { data: serialize(settings) }
  end

  def update
    values = FIELDS.index_with { |key| params[key] }.select { |key, _| params.key?(key) }
    unless values.values.all? { |value| [ true, false ].include?(value) }
      return render_api_error(:bad_request, "利用権限には真偽値を指定してください", status: :bad_request)
    end
    unless values.none? { |key, enabled| enabled && !@available.fetch(key) }
      return render_api_error(:forbidden, "組織に提供されていない機能は許可できません", status: :forbidden)
    end

    if params.key?(:limits)
      return render_api_error(:bad_request, "使用量上限は組織単位で設定してください", status: :bad_request)
    end

    result = membership.with_lock do
      settings = membership.ai_material_membership_setting || membership.build_ai_material_membership_setting
      settings.update!(values)
      changes = settings.previous_changes.slice(*FIELDS.map(&:to_s))
      if changes.any?
        AiAuditEvent.create!(organization: current_organization, actor_user: current_user,
          event: "settings_updated", operation: "membership_settings", details: { target_id: membership.id, changes: changes })
      end
      serialize(settings)
    end
    render json: { data: result }
  end

  private

  def set_available_permissions
    options = AiMaterials::ProcessingOptions.for(current_organization)
    allowed = current_organization.ai_material_tenant_setting&.materials_allowed? || false
    @available = { enabled: allowed, can_upload: allowed, can_split: allowed, can_analyze: allowed && options["transcription"] != "none" }
  end

  def membership
    @membership ||= current_organization.organization_memberships.active.find_by!(user_id: params[:user_id])
  end

  def serialize(settings)
    {
      permissions: FIELDS.index_with { |field| settings&.public_send(field) || false },
      available: @available
    }
  end
end
