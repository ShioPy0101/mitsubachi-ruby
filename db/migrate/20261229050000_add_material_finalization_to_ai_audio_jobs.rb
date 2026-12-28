class AddMaterialFinalizationToAiAudioJobs < ActiveRecord::Migration[8.1]
  # 一括文字起こしのジョブは、無音で求めた区間を候補として受け取り、文字起こしの後に境界を確かめてから素材のファイルを
  # 作る（AiMaterials::MaterialFinalization）。その段階と、境界の判断の記録を持つ。
  # 候補を経ないジョブ（文字起こしなし・命名のみ・端末・Whisper）と過去のジョブは、どちらも NULL のまま。
  def change
    add_column :ai_audio_jobs, :material_phase, :string
    add_column :ai_audio_jobs, :boundary_review, :jsonb
    add_check_constraint :ai_audio_jobs,
      "material_phase IS NULL OR material_phase IN ('candidates', 'transcribing', 'finalizing', 'finalized')", name: "ai_audio_jobs_material_phase"
    add_index :ai_audio_jobs, :id, name: "idx_ai_audio_jobs_material_pending", where: "material_phase IN ('transcribing', 'finalizing')"
  end
end
