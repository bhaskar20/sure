# Configures an uploaded CSV import's columns with Import::ColumnInference. On extract_pdf's lane,
# the feature whose model reads imported files.
class InferCsvColumnsJob < ApplicationJob
  queue_as { Ai::Routes.queue_for(:extract_pdf) }

  def perform(import, token)
    Import::ColumnInference.new(import, token:).call
  end
end
