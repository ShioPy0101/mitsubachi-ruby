module PushNotifications
  # AI素材整理が終わった知らせの中身。ロック画面にも出るので、素材・組織・利用者の名前を入れない。
  # 文面は端末の Service Worker が決め、ここでは結果の種類と開く画面だけを渡す。
  class CompletionMessage
    def initialize(submission)
      @submission = submission
    end

    # 通知を受け取れるのは、今もその処理を閲覧できる本人だけ。終わるまでの間に、組織を外れたり AI の利用を
    # 止められたりすることがある。
    def permitted?
      membership = @submission.organization_membership
      membership.active? && AiMaterials::AccessPolicy.new(user: membership.user, organization: @submission.organization).viewable?
    end

    def to_h
      { type: "ai_completed", outcome: outcome, path: path, tag: "ai-#{@submission.id}" }
    end

    private

    def outcome
      AiMaterials::SubmissionProgress.for([ @submission ]).dig(@submission.id, :state)
    end

    def path
      organization = "/organizations/#{@submission.organization_id}"
      return "#{organization}/ai-batch?submission=#{@submission.id}" if @submission.batch?

      folder = result_folder_id
      folder ? "#{organization}/drive/folder/#{folder}" : "#{organization}/drive"
    end

    # ドライブ統合型には履歴の画面が無いので、素材を保存したフォルダを開く。
    def result_folder_id
      folders = @submission.ai_audio_jobs.includes(:source).map { |job| job.output_folder_id || job.destination_id || job.source.parent_id }.uniq
      # one? は nil を数えないので、直下と1つのフォルダに分かれた場合を見落とす。
      return unless folders.size == 1

      @submission.organization.drive_items.active.directory.find_by(id: folders.first)&.id
    end
  end
end
