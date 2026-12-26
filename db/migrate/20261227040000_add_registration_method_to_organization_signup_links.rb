class AddRegistrationMethodToOrganizationSignupLinks < ActiveRecord::Migration[8.1]
  # 既存のリンクは、これまでどおりメールアドレスと X の両方で登録できる（any）。
  def change
    add_column :organization_signup_links, :registration_method, :string, null: false, default: "any"
    add_check_constraint :organization_signup_links, "registration_method IN ('any', 'email', 'x_twitter')",
      name: "organization_signup_links_registration_method"
  end
end
