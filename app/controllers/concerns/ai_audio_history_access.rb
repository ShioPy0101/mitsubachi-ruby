# AI素材整理の処理（ジョブと、それを束ねる submission）の閲覧範囲。
#
# 処理は所属（OrganizationMembership）が持ち主なので、一般の利用者と組織の管理者は本人の処理だけを読める。
# システム管理者は所属が無くても、AI の利用を止めた組織でも、選んだ組織のメンバー全員の処理を読める。どちらも組織の境界は必ず付ける。
# ここで広げるのは閲覧だけで、再試行などの操作の対象は各 controller が本人の所属から探す。
module AiAudioHistoryAccess
  HISTORY_PER_PAGE = 20
  JOB_STATUS_INCLUDES = [ :source, :ai_audio_submission, { organization_membership: :user, ai_audio_segments: :ai_audio_analysis } ].freeze

  private

  def ai_access
    @ai_access ||= AiMaterials::AccessPolicy.new(user: current_user, organization: current_organization)
  end

  def readable_history(scope)
    scope = scope.where(organization: current_organization)
    ai_access.views_all_members? ? scope : scope.where(organization_membership: current_membership)
  end

  def readable_jobs
    readable_history(AiAudioJob)
  end

  # 閲覧者が操作できる処理か。閲覧できても、本人の有効な所属で始めたものだけを操作できる。
  def operable?(record)
    operable_membership.present? && record.organization_membership_id == operable_membership.id
  end

  def operable_membership
    return @operable_membership if defined?(@operable_membership)

    @operable_membership = ai_access.enabled? ? current_membership : nil
  end

  # 複数のメンバーの処理を並べる応答にだけ、始めた人と、閲覧者が操作できるかを添える。
  # 本人の処理だけを読む利用者への応答は変えない。
  def history_origin(record)
    return {} unless ai_access.views_all_members?

    user = record.organization_membership.user
    { started_by: { id: user.id, name: user.safe_display_name }, operable: operable?(record) }
  end

  # 新しい順の1ページ。続きは next_before を before に渡して読む（処理中に行が増えてもずれない）。
  # 不正な位置ではエラーを返すので、呼び出し側は performed? を確かめる。
  #
  # @return [Array(Array<ApplicationRecord>, Integer)] 1ページ分の行と、続きがあるときの next_before
  def history_page(scope)
    before = params[:before]
    if before.present? && !AiMaterials::StartSubmission.valid_id?(Integer(before, exception: false))
      render_api_error(:bad_request, "履歴の位置が正しくありません", status: :bad_request)
      return
    end

    scope = scope.where(id: ...before.to_i) if before.present?
    page = scope.order(id: :desc).limit(HISTORY_PER_PAGE + 1).to_a
    records = page.first(HISTORY_PER_PAGE)
    [ records, (records.last.id if page.size > HISTORY_PER_PAGE) ]
  end
end
