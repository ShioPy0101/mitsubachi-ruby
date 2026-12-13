class Api::V1::Admin::OrganizationsController < Api::V1::Admin::BaseController
  SORT_COLUMNS = {
    "created_at" => :created_at,
    "name" => :name
  }.freeze
  TEMPLATES = %w[standard audio_materials].freeze

  def index
    scope = scoped_organizations
    scope = scope.where("organizations.name ILIKE ?", "%#{sanitize_sql_like(params[:q])}%") if params[:q].present?
    scope = scope.order(sort_column => sort_direction, id: :asc)

    records, meta = paginate(scope)
    render json: {
      data: records.map { |organization| organization_json(organization) },
      meta: meta
    }
  end

  def show
    organization = scoped_organizations.find_by(id: params[:id])
    return render_not_found if organization.nil?

    render json: { data: organization_json(organization) }
  end

  def create
    template = params.require(:organization).fetch(:template, "standard")
    unless TEMPLATES.include?(template)
      return render_api_error(:invalid_organization_template, "組織テンプレートを選択してください", status: :unprocessable_content)
    end

    organization = Organization.new(organization_params)
    organization.audio_only_uploads = true if template == "audio_materials"
    Organization.transaction do
      organization.save!
      if template == "audio_materials"
        options = AiMaterials::ProcessingOptions::DEFAULTS.merge("enabled" => true, "transcription" => "browser")
        organization.create_ai_material_tenant_setting!(processing_options: options)
      end
      record_admin_operation!(
        operation_type: "organization.created",
        target: organization,
        organization: organization,
        changes: { name: [ nil, organization.name ], template: [ nil, template ] }
      )
    end
    render json: { data: organization_json(organization) }, status: :created
  rescue ActiveRecord::RecordInvalid => error
    render json: { errors: error.record.errors.full_messages }, status: :unprocessable_content
  end

  def update
    organization = scoped_organizations.find_by(id: params[:id])
    return render_not_found if organization.nil?

    before = organization.slice("name", "description")
    if organization.update(organization_params)
      record_admin_operation!(
        operation_type: "organization.settings_updated",
        target: organization,
        organization: organization,
        changes: changed_values(before, organization.slice("name", "description"))
      )
      render json: { data: organization_json(organization) }
    else
      render_validation_error(organization)
    end
  end

  private

  def organization_params
    params.require(:organization).permit(:name, :description)
  end

  def sort_column
    SORT_COLUMNS.fetch(params[:sort].to_s, :created_at)
  end

  def organization_json(organization)
    drive_items = organization.drive_items
    {
      id: organization.id,
      name: organization.name,
      description: organization.description,
      users_count: organization.organization_memberships.active.count,
      drive_items_count: drive_items.count,
      storage_bytes: drive_items.not_purged.file.sum(:file_size),
      created_at: organization.created_at,
      updated_at: organization.updated_at
    }
  end

  def sanitize_sql_like(value)
    ActiveRecord::Base.sanitize_sql_like(value.to_s)
  end

  def changed_values(before, after)
    before.each_with_object({}) do |(key, old_value), changes|
      new_value = after[key]
      changes[key] = [ old_value, new_value ] if old_value != new_value
    end
  end
end
