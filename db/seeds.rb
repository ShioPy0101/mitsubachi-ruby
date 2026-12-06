# This file should ensure the existence of records required to run the application in every environment (production,
# development, test). The code here should be idempotent so that it can be executed at any point in every environment.
# The data can then be loaded with the bin/rails db:seed command (or created alongside the database with db:setup).
#
# Example:
#
#   ["Action", "Comedy", "Drama", "Horror"].each do |genre_name|
#     MovieGenre.find_or_create_by!(name: genre_name)
#   end
FeatureFlag.insert_all(
  %w[ai_material_management audio_material_upload audio_auto_split audio_transcription audio_search].map { |key| { key: key } },
  unique_by: :key
)
