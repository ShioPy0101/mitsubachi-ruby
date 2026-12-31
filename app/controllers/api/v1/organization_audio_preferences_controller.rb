class Api::V1::OrganizationAudioPreferencesController < ApplicationController
  before_action :authenticate_user!
  before_action :set_current_organization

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
      limits: enabled ? AiMaterials::Limits.for_client : nil
    } }
  end
end
