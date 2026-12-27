# 他組織の文字起こしや、外部AIとのやり取りの本文を見た操作の記録。
#
# 一覧と要点の表示では残さず、本文を返すときだけ残す。記録できなければ本文も返さない。誰が見たか分からないまま
# 本文を渡さないため。Recorder は保存に失敗すると nil を返す。
module AiTraceAudit
  private

  # @return [Boolean] 本文を返してよいか。false のときは応答済み
  def record_content_access!(operation_type, organization_id:, metadata:)
    organization = Organization.find_by(id: organization_id)
    return true if OperationLogs::Recorder.record!(operation_type: operation_type, actor_user: current_user, organization: organization,
      metadata: metadata, request: request)

    render json: { error: { code: "audit_unavailable", message: "閲覧の記録を保存できないため、内容を表示できません" } }, status: :service_unavailable
    false
  end
end
