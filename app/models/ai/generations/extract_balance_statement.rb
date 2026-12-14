# A loan or mortgage statement's balance owed and terms, or a property valuation's value, as of
# the document's date. PdfImport turns it into one valuation row for review.
class Ai::Generations::ExtractBalanceStatement < Ai::Generation
  include Ai::PdfReading::Pages

  feature :extract_pdf
  prompt "extract_balance_statement"
  schema_name "balance_statement"

  RATE_TYPES = %w[fixed variable].freeze

  schema({
    type: "object",
    properties: {
      institution_name: NULLABLE_STRING, account_name: NULLABLE_STRING, account_number: NULLABLE_STRING,
      currency: NULLABLE_STRING, statement_date: NULLABLE_STRING, balance: NULLABLE_NUMBER,
      interest_rate: NULLABLE_NUMBER, rate_type: { type: %w[string null], enum: RATE_TYPES + [ nil ] },
      loan_type: { type: %w[string null], enum: Loan::SUBTYPES.keys + [ nil ] },
      original_amount: NULLABLE_NUMBER, payment_amount: NULLABLE_NUMBER, payment_due_date: NULLABLE_STRING,
      page: { type: %w[integer null] }
    },
    required: %w[institution_name account_name account_number currency statement_date balance interest_rate rate_type
                 loan_type original_amount payment_amount payment_due_date page],
    additionalProperties: false
  }.freeze)

  # Each field from the first batch that printed it: the summary these documents lead with.
  def merge_values(values)
    raise Ai::Error::InvalidOutput, "no extraction answered" if values.empty?

    schema[:properties].keys.to_h { |key| [ key, values.lazy.map { _1[key] }.find { !_1.nil? && _1 != "" } ] }
  end
end
