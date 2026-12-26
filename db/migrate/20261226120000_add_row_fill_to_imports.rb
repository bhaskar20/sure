class AddRowFillToImports < ActiveRecord::Migration[8.1]
  def change
    add_column :imports, :inflow_col_label, :string
    add_column :imports, :row_fill, :jsonb, default: {}, null: false
    add_column :import_rows, :ai_filled, :string, array: true, default: [], null: false
  end
end
