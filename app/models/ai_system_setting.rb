# AI素材整理のシステム共通設定（1行）。運用中に変える値だけを置く。行が無いときは既定値を使う。
class AiSystemSetting < ApplicationRecord
  validates :singleton, inclusion: { in: [ true ] }
  validates :max_source_bytes, numericality: { only_integer: true, in: AiMaterials::Limits::SOURCE_BYTES_RANGE }

  # キャッシュしない。変更は次の要求から効く。
  def self.current
    find_by(singleton: true) || new(singleton: true, max_source_bytes: AiMaterials::Limits::DEFAULT_SOURCE_BYTES)
  end

  def settings_json
    { max_source_bytes: max_source_bytes, lock_version: lock_version }
  end
end
