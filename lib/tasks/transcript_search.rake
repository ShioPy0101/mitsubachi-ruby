namespace :mitsubachi do
  desc "Build transcript sentences for recordings that have never been opened, so that they can be searched"
  task backfill_transcript_sentences: :environment do
    dry_run = ActiveModel::Type::Boolean.new.cast(ENV.fetch("DRY_RUN", "true"))
    puts "dry_run=#{dry_run} jobs=#{AiMaterials::TranscriptSentences.backfill!(dry_run: dry_run)}"
  end
end
