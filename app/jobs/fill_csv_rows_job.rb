# Fills the CSV rows the column mapping couldn't read with Import::RowFill.
class FillCsvRowsJob < ApplicationJob
  queue_as { Ai::Routes.queue_for(:read_csv) }

  def perform(import, token)
    Import::RowFill.new(import, token:).call
  end
end
