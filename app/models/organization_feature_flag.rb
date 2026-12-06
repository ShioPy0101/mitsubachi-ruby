class OrganizationFeatureFlag < ApplicationRecord
  belongs_to :organization
  belongs_to :feature_flag
end
