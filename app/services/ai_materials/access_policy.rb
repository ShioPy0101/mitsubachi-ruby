module AiMaterials
  # 組織の AI 機能の認可。閲覧（viewable?）と、編集・再試行・開始などの操作（enabled? / can_start?）を分けて判定する。
  #
  # システム管理者は、所属が無くても、AI の利用を止めた組織でも閲覧できる。保存済みの結果を読むだけで、AI を動かさず
  # 利用枠も使わないため。操作には一般の利用者と同じく、AI の利用の許可と有効な所属が要る。操作は所属
  # （OrganizationMembership）を処理の持ち主・配分・監査の単位にしているため、閲覧のための例外を操作に広げない。
  # 新しい操作の入口が判定を選び忘れても権限が広がらないよう、従来からある enabled? を厳しい側のまま残す。
  class AccessPolicy
    def initialize(user:, organization:)
      @user = user
      @organization = organization
    end

    # 結果を編集し、始めた処理を続けられるか。
    def enabled?
      active_user? && operation_blockers.empty?
    end

    # 保存済みの結果と処理の履歴を閲覧できるか。システム管理者以外は、操作できる利用者だけが閲覧できる。
    def viewable?
      active_user? && (@user.system_admin? || enabled?)
    end

    # 解析結果から音声区間を切り出してダウンロードできるか。元の音声と保存済みの結果を読むだけなので、本文の編集とは
    # 分けて、閲覧と同じ相手に許す。取得はファイルアクセス履歴に残す（TranscriptExport.claim!）。
    def exportable?
      viewable?
    end

    # 文字起こしを端末に残して、オフラインで読めるか。組織が許可し、有効な所属があるときに限る。システム管理者の
    # 閲覧の例外は広げない。所属を外しても、端末から消すきっかけが無くなるため。
    def stores_offline?
      enabled? && @organization.offline_transcripts_allowed?
    end

    # 閲覧できても操作できない理由。画面が、所属が無いことと AI の利用を止めたことを区別して案内するために使う。
    #
    # @return [Array<String>] ai_disabled（AI の利用を止めた組織）、not_member（有効な所属が無い）。両方のこともある
    def operation_blockers
      [ ("ai_disabled" unless @organization.ai_usage_policy.ai_enabled), ("not_member" unless member?) ].compact
    end

    # 組織のほかのメンバーが始めた処理も閲覧できるか。システム管理者以外は、本人の処理だけを閲覧できる。
    def views_all_members?
      viewable? && @user.system_admin?
    end

    # 処理の入口（drive / batch）から新しい処理を始められるか。編集や、始めた処理の再試行は enabled? で判定する。
    # 入口を閉じても、過去の結果の閲覧と始めた処理の続きは止めないため。
    def can_start?(mode)
      enabled? && @organization.ai_usage_policy.processing_mode_enabled?(mode)
    end

    def options
      @options ||= ProcessingOptions.for(@organization)
    end

    private

    def active_user?
      @user.present? && !@user.suspended?
    end

    def member?
      @user.present? && @user.active_membership_for(@organization).present?
    end
  end
end
