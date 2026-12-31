class AddNamingExamplesToOrganizations < ActiveRecord::Migration[8.1]
  # AI が素材に付ける名前の、組織が希望する形式や具体例。空なら AI がこれまでどおり名前を決める。
  def change
    add_column :organizations, :naming_examples, :string, array: true, null: false, default: []
  end
end
