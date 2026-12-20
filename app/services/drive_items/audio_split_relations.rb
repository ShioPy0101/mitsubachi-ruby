module DriveItems
  class AudioSplitRelations
    PAGE_SIZE = 5

    def initialize(organization:, visible_items:)
      @organization = organization
      @visible_items = visible_items
    end

    def for(item, page:)
      return { source: nil, runs: [], next_page: nil } unless item.file?

      # 命名のみのジョブは素材を切り出さない（区間は元ファイルそのもの）ので、分割の関係に含めない。
      parents = AiAudioJob.where(organization: @organization, state: "completed")
        .where("(ai_audio_jobs.processing_options->>'naming_only') IS DISTINCT FROM 'true'")
      segments = AiAudioSegment.where(drive_item_id: @visible_items.file.select(:id))
      runs = parents.where(source_id: item.id, id: segments.select(:ai_audio_job_id))
        .order(id: :desc).offset((page - 1) * PAGE_SIZE).limit(PAGE_SIZE + 1).to_a
      selected = runs.first(PAGE_SIZE)
      visible_segments = segments.where(ai_audio_job_id: selected.map(&:id)).includes(:drive_item)
        .order(:position, :id).group_by(&:ai_audio_job_id)
      folders = @visible_items.directory.where(id: selected.filter_map(&:output_folder_id)).index_by(&:id)

      membership = segments.where(drive_item_id: item.id, ai_audio_job_id: parents.select(:id)).order(id: :desc).first
      if membership
        source = @visible_items.file.find_by(id: membership.ai_audio_job.source_id)
      end
      {
        source: source && file_reference(source).merge(start_ms: membership.start_ms, end_ms: membership.end_ms),
        runs: selected.map do |job|
          {
            id: job.id, created_at: job.created_at, folder: file_reference(folders[job.output_folder_id]),
            segments: visible_segments.fetch(job.id, []).map do |segment|
              file_reference(segment.drive_item).merge(start_ms: segment.start_ms, end_ms: segment.end_ms)
            end
          }
        end,
        next_page: runs.size > PAGE_SIZE ? page + 1 : nil
      }
    end

    private

    def file_reference(item)
      { id: item.id, name: item.filename } if item
    end
  end
end
