class AiAuditEvent < ApplicationRecord
  # gateway_request_id・provider_calls・outline は details から DB が作る生成列。provider_calls は provider_posts から、
  # outline は details から、送信本文と生の応答を除いたもの。一覧と検索はこの列を読み、details を読まない。
  belongs_to :organization, optional: true
  belongs_to :actor_user, class_name: "User", optional: true

  def audit_json(include_system_usage: false)
    # 生の応答は数MBになり得るので、一覧には載せず、あることだけを伝える。本文は AIリクエスト履歴の詳細で読む。
    visible_details = details.except("provider_posts", "provider_response")
    visible_details = visible_details.merge("provider_response_saved" => true) if details.key?("provider_response")
    if !include_system_usage && details["limit_scope"] == "system"
      # システム全体の使用量には別組織の使用量が含まれる。
      visible_details = visible_details.except("limit_used")
    end
    {
      id: id, created_at: created_at, organization_id: organization_id, actor_user_id: actor_user_id,
      audio_job_id: audio_job_id, analysis_id: analysis_id, event: event, operation: operation,
      provider_posts: provider_posts.map { |post| post.except("body") }, details: visible_details
    }
  end
  def provider_posts
    Array(details["provider_posts"]).grep(Hash).map do |post|
      post.slice("destination", "sent_at", "gateway_request_id", "provider_request_id", "status", "body", "body_expired_at")
    end
  end
end
