class Api::V1::OrganizationAudioPreferencesController < ApplicationController
  before_action :authenticate_user!
  before_action :set_current_organization
  before_action :require_preferences_manager!, only: :update

  def show
    response.headers["Cache-Control"] = "private, no-store"
    policy = AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization)
    enabled = policy.enabled?
    render json: { data: {
      # enabled は閲覧の可否、can_operate は編集・再試行などの操作の可否。システム管理者は、所属の無い組織と
      # AI の利用を止めた組織では閲覧だけができる。どちらの理由かは operation_blockers で伝える。
      # 処理の設定は操作できる利用者にだけ返し、閲覧だけの画面がブラウザ処理の再開などを始めないようにする。
      enabled: policy.viewable?, can_operate: enabled, operation_blockers: policy.operation_blockers, audio_only_uploads: current_organization.audio_only_uploads?,
      audio_organizing: enabled ? { **policy.options.slice("detection", "transcription", "gemini"),
        "content_placement" => AiMaterials::ProcessingOptions.places_by_content?(policy.options) } : nil,
      # 新しい処理を始められる入口。閲覧・操作の可否は enabled と can_operate で判定する。
      processing_modes: AiUsagePolicy::PROCESSING_MODES.index_with { |mode| policy.can_start?(mode) },
      batch_max_sources: policy.can_start?("batch") ? current_organization.ai_usage_policy.batch_max_sources : nil,
      # 入力の確認と案内のための値。最終的な判定は各 API が行う。
      limits: enabled ? AiMaterials::Limits.for_client : nil,
      naming_examples: enabled ? current_organization.naming_examples : nil,
      can_manage: enabled && preferences_manager?,
      # 文字起こしを端末に保存してよいか。
      offline_transcripts: policy.stores_offline?
    } }
  end

  # 変えられるのは、素材の命名の参考例だけ。処理方式や利用量は AI 利用ポリシーで管理する。
  def update
    examples = AiMaterials::NamingExamples.normalize(params[:naming_examples])
    current_organization.with_lock do
      current_organization.update!(naming_examples: examples)
      changes = current_organization.previous_changes.slice("naming_examples")
      if changes.any?
        record_operation!(operation_type: "organization.naming_examples_updated", target: current_organization,
          organization: current_organization, changes: changes)
      end
    end
    show
  rescue AiMaterials::NamingExamples::Invalid
    render_validation_failed([ "素材の名前は1件#{AiMaterials::NamingExamples::MAX_LENGTH}文字以内、#{AiMaterials::NamingExamples::MAX_COUNT}件までで入力してください。" ])
  end

  private

  # ほかのメンバーが処理する素材の名前にも影響するので、タグの改名と同じく組織の管理者に限る。
  def require_preferences_manager!
    return if preferences_manager?

    render_api_error(:forbidden, "素材の命名の設定を変更する権限がありません", status: :forbidden)
  end

  def preferences_manager?
    current_user.system_admin? || current_membership&.organization_admin? || false
  end
end
