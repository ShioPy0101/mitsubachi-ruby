module AiMaterials
  # オフラインで読むために端末に残す文字起こし。プレビューに出る最新の結果から、読むのに要る項目だけを選ぶ。
  # 音声、元の文字起こし、編集履歴、処理に使ったモデルなどは含めない。
  class OfflineTranscript
    MAX_ITEMS = 200

    # @param items [ActiveRecord::Relation<DriveItem>] 利用者が見られる、組織のファイル
    def initialize(organization:, items:)
      @organization = organization
      @items = items.file
    end

    # 今も見られるファイルの版。名前・本文・要約のどれが変わっても値が変わる。
    #
    # @return [Array<Hash>] drive_item_id と version。見られないもの、文字起こしの無いものは含まない
    def versions
      names = @items.pluck(:id, :updated_at).to_h
      jobs = latest_jobs(names.keys)
      stamps = job_stamps(jobs.values.uniq)
      names.filter_map do |id, updated_at|
        job_id = jobs[id]
        next unless job_id

        { drive_item_id: id, version: Digest::SHA256.hexdigest([ updated_at.to_f, job_id, stamps[job_id] ].join("/")).first(16) }
      end
    end

    # @return [Hash, nil] 保存する内容。まだ読める文字起こしが無ければ nil
    def find(id)
      item = @items.find(id)
      # 読む間に直されたら、次の確認で版が違うと分かるよう、中身より先に求める。
      version = self.class.new(organization: @organization, items: @items.where(id: item.id)).versions.first
      job = AiAudioJob.where(organization: @organization).find_by(id: latest_jobs([ item.id ])[item.id])
      content = job && (job.source_id == item.id ? recording(job, item) : material(job, item))
      return if version.nil? || content.nil? || (content[:materials].empty? && content[:sentences].empty?)

      { **version, name: item.filename, **content }
    end

    private

    # 元の録音なら最新の認識結果、分割した素材なら切り出したときのジョブ。プレビューの優先順と同じ。
    def latest_jobs(ids)
      jobs = TranscriptQuery.completed_jobs(@organization)
      cut = AiAudioSegment.where(drive_item_id: ids, ai_audio_job_id: jobs.select(:id)).group(:drive_item_id).maximum(:ai_audio_job_id)
      cut.merge(jobs.where(source_id: ids).group(:source_id).maximum(:id))
    end

    # 全体補正の結果は Go が書き、ジョブの行は変わらない。結果に関わるすべての行の更新時刻を見る。
    def job_stamps(ids)
      segments = AiAudioSegment.where(ai_audio_job_id: ids)
      stamps = [
        AiAudioAnalysis.joins(:ai_audio_segment).merge(segments).group("ai_audio_segments.ai_audio_job_id").maximum(:updated_at),
        AiAudioTranscriptEdit.where(ai_audio_job_id: ids).group(:ai_audio_job_id).maximum(:updated_at),
        review_stamps(ids)
      ]
      ids.index_with { |id| stamps.map { |stamp| stamp[id]&.to_f }.join("/") }
    end

    def review_stamps(ids)
      return {} if ids.empty? || !CollectionReview.available?

      AiAudioJob.where(id: ids).joins("JOIN #{CollectionReview::TABLE} AS review ON review.audio_job_id = ai_audio_jobs.id")
        .pluck(:id, Arel.sql("review.updated_at")).to_h
    end

    def recording(job, item)
      query = TranscriptQuery.new(organization: @organization, source: item)
      materials = query.materials(job, job.ai_audio_segments.order(:start_ms, :position).includes(:ai_audio_analysis).to_a)
      sentences = query.sentences(job)
      {
        summary: SourceAnalysis.result_json(job)&.dig(:summary, "summary").presence,
        materials: materials.map { |entry| offline_material(entry, sentences) }, sentences: sentences.map { |entry| entry.slice(:start_ms, :end_ms, :text) }
      }
    end

    # 文章区間の無い古い結果では、素材ごとの本文を残す。あれば同じ本文を二重に残さない。
    def offline_material(entry, sentences)
      entry.slice(:start_ms, :end_ms, :title, :summary).merge(text: sentences.empty? ? entry[:text] : nil)
    end

    def material(job, item)
      segment = job.ai_audio_segments.where(drive_item_id: item.id).includes(:ai_audio_analysis).order(id: :desc).first
      result = segment&.ai_audio_analysis&.result_json(collection_transcription: CollectionReview.final_texts(job.id)[segment.id])
      return unless result && result[:transcription_state] == "succeeded" && !result[:transcription_invalid]

      sentences = TranscriptQuery.file_sentences(segment).map { |entry| entry.slice(:start_ms, :end_ms, :text) }
      text = SourceAnalysis.transcript(result).presence if sentences.empty?
      # 素材のファイルは1つの区間なので、区間の一覧は要らない。本文しか無いときだけ1件にして残す。
      { summary: result.dig(:summary, "summary").presence, sentences: sentences,
        materials: text ? [ { start_ms: 0, end_ms: segment.end_ms - segment.start_ms, title: nil, summary: nil, text: text } ] : [] }
    end
  end
end
