# Fills the CSV rows the column mapping couldn't read with Import::RowFill. On extract_pdf's lane,
# the feature whose model reads imported files.
class FillCsvRowsJob < ApplicationJob
  queue_as { Ai::Routes.queue_for(:extract_pdf) }

  def perform(import, token)
    Import::RowFill.new(import, token:).call
  end
end
