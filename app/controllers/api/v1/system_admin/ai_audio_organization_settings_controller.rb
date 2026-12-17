class Api::V1::SystemAdmin::AiAudioOrganizationSettingsController < Api::V1::SystemAdmin::BaseController
  before_action :set_current_organization

  # 利用許可・文字起こし方式・利用量の上限は AI利用ポリシーで管理する（組織ごとに二重に持たない）。
  POLICY_FIELDS = %w[materials_allowed analysis_paused cloud_transcription_provider limits].freeze

  rescue_from AiMaterials::ProcessingOptions::Invalid, with: -> {
    render_api_error(:invalid_settings, "音声処理方式を確認してください", status: :unprocessable_content)
  }

  def show
    render json: { data: settings_json }
  end

  def update
    body = request.request_parameters
    options = body["processing_options"]
    if body.key?("processing_options") && !options.is_a?(Hash)
      raise AiMaterials::ProcessingOptions::Invalid
    end
    if (body.keys & POLICY_FIELDS).any? || (options && (options.keys & AiMaterials::ProcessingOptions::POLICY_KEYS).any?)
      return render_api_error(:managed_by_policy, "AIの利用許可・文字起こし方式・利用量の上限はAI利用ポリシーで設定してください",
        status: :unprocessable_content)
    end

    # 既存の Front からの更新を段階的なデプロイ中も受け付ける。
    audio_only = body["audio_only_uploads"]
    raise AiMaterials::ProcessingOptions::Invalid if body.key?("audio_only_uploads") && ![ true, false ].include?(audio_only)

    current_organization.with_lock do
      changes = {}
      if options
        current = AiMaterials::ProcessingOptions.for(current_organization)
        tuning = AiMaterials::ProcessingOptions.validate!(current.merge(options)).except(*AiMaterials::ProcessingOptions::POLICY_KEYS)
        record = current_organization.ai_material_tenant_setting || current_organization.build_ai_material_tenant_setting
        # 旧項目（ポリシーへ移した値）は削除用の後続リリースまで残し、音声処理の調整値だけを書き換える。
        record.update!(processing_options: record.processing_options.slice(*AiMaterials::ProcessingOptions::POLICY_KEYS).merge(tuning))
        changes.merge!(record.previous_changes.slice("processing_options"))
      end
      unless audio_only.nil?
        current_organization.update!(audio_only_uploads: audio_only)
        changes.merge!(current_organization.previous_changes.slice("audio_only_uploads"))
      end
      if changes.any?
        AiAuditEvent.create!(organization: current_organization, actor_user: current_user,
          event: "settings_updated", operation: "tenant_settings", details: { changes: changes })
      end
    end
    show
  end

  private

  def settings_json
    policy = current_organization.ai_usage_policy
    {
      ai_usage_policy: policy.summary_json,
      materials_allowed: policy.ai_enabled,
      audio_only_uploads: current_organization.audio_only_uploads?,
      cloud_transcription_provider: policy.cloud_transcription_provider,
      processing_options: AiMaterials::ProcessingOptions.for(current_organization),
      models: AiMaterials::ProcessingOptions::MODELS,
      limits: policy.summary_json.fetch(:limits),
      maximums: AiMaterials::UsageBudget::MAXIMUMS,
      usage: usage_json
    }
  end

  # 今の期間の利用実績（UTC の日・月）。上限の判定と同じ数え方（AiAudioAnalysisUsage.counted）。
  # 上限の4項目と同じ名前で返す。補正・要約は素材の数。
  def usage_json
    now = Time.current.utc
    periods = { daily: now.beginning_of_day, monthly: now.beginning_of_month }
    audio = AiAudioAnalysisUsage.period_totals(current_organization.id, "transcription", :audio_ms, periods)
    items = AiAudioAnalysisUsage.period_totals(current_organization.id, "summary", :request_count, periods)
    {
      cloud_audio_daily_ms: audio[:daily], cloud_audio_monthly_ms: audio[:monthly],
      summary_daily_requests: items[:daily], summary_monthly_requests: items[:monthly]
    }
  end
end
