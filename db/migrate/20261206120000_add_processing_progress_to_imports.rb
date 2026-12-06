class AddProcessingProgressToImports < ActiveRecord::Migration[8.1]
  def change
    add_column :imports, :processing_progress, :jsonb, default: {}, null: false
  end
end
