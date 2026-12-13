class AddDocumentDataKindsToImports < ActiveRecord::Migration[8.1]
  def change
    add_column :imports, :document_data_kinds, :string, array: true, default: [], null: false
  end
end
