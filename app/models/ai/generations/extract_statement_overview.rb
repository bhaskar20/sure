# A statement's identity and balances, from its first and last pages only: who and where it is
# from, its currency and period, and the balances it opens and closes with. Read before the rows
# are, so every batch of ExtractBankStatement knows the whole statement it is part of.
class Ai::Generations::ExtractStatementOverview < Ai::Generation
  include Ai::PdfReading::Pages

  feature :extract_pdf
  prompt "extract_statement_overview"
  schema_name "statement_overview"

  schema({
    type: "object",
    properties: {
      bank_name: NULLABLE_STRING, account_holder: NULLABLE_STRING, account_number: NULLABLE_STRING, currency: NULLABLE_STRING,
      statement_period: {
        type: %w[object null],
        properties: { start_date: NULLABLE_STRING, end_date: NULLABLE_STRING },
        required: %w[start_date end_date],
        additionalProperties: false
      },
      opening_balance: NULLABLE_NUMBER,
      closing_balance: NULLABLE_NUMBER,
      summary: NULLABLE_STRING
    },
    required: %w[bank_name account_holder account_number currency statement_period opening_balance closing_balance summary],
    additionalProperties: false
  }.freeze)

  # Pages in document order: the details come from the first page that shows them, the closing
  # figures from the last.
  def merge_values(values)
    raise Ai::Error::InvalidOutput, "no overview answered" if values.empty?

    first = ->(key) { values.lazy.map { _1[key] }.find(&:present?) }
    last = ->(key) { values.reverse.lazy.map { _1[key] }.find(&:present?) }
    periods = values.filter_map { _1[:statement_period] }
    {
      bank_name: first.(:bank_name), account_holder: first.(:account_holder), account_number: first.(:account_number),
      currency: first.(:currency), summary: first.(:summary),
      opening_balance: first.(:opening_balance), closing_balance: last.(:closing_balance),
      statement_period: { start_date: periods.lazy.map { _1[:start_date] }.find(&:present?),
                          end_date: periods.reverse.lazy.map { _1[:end_date] }.find(&:present?) }
    }
  end
end
