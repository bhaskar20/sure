# Configures an uploaded CSV import's columns with Import::ColumnInference.
class InferCsvColumnsJob < ApplicationJob
  queue_as { Ai::Routes.queue_for(:read_csv) }

  def perform(import, token)
    Import::ColumnInference.new(import, token:).call
  end
end
