class AddColumnInferenceToImports < ActiveRecord::Migration[8.1]
  def change
    add_column :imports, :column_inference, :jsonb, default: {}, null: false
  end
end
