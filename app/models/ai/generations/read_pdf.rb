# What an uploaded PDF is and what it says: its document type, a summary and the
# statement's key figures and which kinds of data it holds, from the first batch of its pages.
class Ai::Generations::ReadPdf < Ai::Generation
  include Ai::PdfReading::Pages

  feature :extract_pdf
  prompt "read_pdf"
  schema_name "document_analysis"

  schema({
    type: "object",
    properties: {
      document_type: { type: %w[string null], enum: Import::DOCUMENT_TYPES + [ nil ] },
      summary: { type: %w[string null] },
      # One flag per kind, not a list: an array property would read as a batched answer (Ai::Schema).
      data_kinds: {
        type: %w[object null],
        properties: Import::DOCUMENT_DATA_KINDS.to_h { [ _1.to_sym, { type: %w[boolean null] } ] },
        required: Import::DOCUMENT_DATA_KINDS,
        additionalProperties: false
      },
      extracted_data: {
        type: %w[object null],
        properties: {
          institution_name: NULLABLE_STRING, statement_period_start: NULLABLE_STRING, statement_period_end: NULLABLE_STRING,
          transaction_count: { type: %w[integer null] }, opening_balance: NULLABLE_NUMBER, closing_balance: NULLABLE_NUMBER,
          currency: NULLABLE_STRING, account_holder: NULLABLE_STRING
        },
        required: %w[institution_name statement_period_start statement_period_end transaction_count opening_balance
                     closing_balance currency account_holder],
        additionalProperties: false
      }
    },
    required: %w[document_type summary data_kinds extracted_data],
    additionalProperties: false
  }.freeze)

  # A statement page answered after a cover page is the answer to keep: splitting a batch can
  # classify both, and by then there is no retry left. No answer at all (no slice fitted) is
  # unusable, so Auto reads another way rather than classify the file as nothing.
  def merge_values(values)
    values.find { Ai::PdfReading::STATEMENT_TYPES.include?(_1[:document_type].to_s) } || values.first ||
      raise(Ai::Error::InvalidOutput, "no batch of the document was answered")
  end
end
