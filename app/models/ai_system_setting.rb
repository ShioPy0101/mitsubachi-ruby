# AI素材整理のシステム共通設定（1行）。行が無いときもDBと同じ既定値を使う。
class AiSystemSetting < ApplicationRecord
  validates :singleton, inclusion: { in: [ true ] }
  validates :compression_enabled, inclusion: { in: [ true, false ] }
  validates :audio_speed, numericality: { in: 1.0..2.0 }
  AiMaterials::Limits::SETTING_RANGES.each do |attribute, range|
    validates attribute, numericality: { only_integer: true, in: range }
  end

  # キャッシュしない。変更は次の操作から効く。
  def self.current
    find_by(singleton: true) || new(singleton: true)
  end

  def limits_json
    { max_source_bytes: max_source_bytes, max_sources: max_sources,
      max_source_duration_ms: max_source_duration_ms, max_segments: max_segments }
  end

  def compression_json
    { compression_enabled: compression_enabled, compression_threshold_db: compression_threshold_db }
  end

  def split_settings_json
    limits_json.slice(:max_source_duration_ms, :max_segments).merge(compression_json, audio_speed: audio_speed.to_f, maximum_pause_ms: maximum_pause_ms)
  end

  def settings_json
    limits_json.merge(compression_json, audio_speed: audio_speed.to_f, maximum_pause_ms: maximum_pause_ms, lock_version: lock_version)
  end
end
