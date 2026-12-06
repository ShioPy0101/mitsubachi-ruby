class FeatureFlag < ApplicationRecord
  has_many :organization_feature_flags, dependent: :destroy

  validates :key, presence: true, uniqueness: true,
                  length: { maximum: 64 },
                  format: { with: /\A[a-z][a-z0-9_]*\z/ }
end
