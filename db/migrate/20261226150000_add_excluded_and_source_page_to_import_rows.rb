class AddExcludedAndSourcePageToImportRows < ActiveRecord::Migration[8.1]
  def change
    add_column :import_rows, :excluded, :boolean, default: false, null: false
    add_column :import_rows, :source_page, :integer
  end
end
