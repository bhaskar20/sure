# An investment or retirement statement's positions, trades and balances, from every page,
# batched by Ai::Batch like a bank statement. PdfImport::InvestmentRows turns the answer into
# trades and position adjustments for review.
class Ai::Generations::ExtractInvestmentStatement < Ai::Generation
  include Ai::PdfReading::Pages

  feature :extract_pdf
  prompt "extract_investment_statement"
  schema_name "investment_statement"

  # Every position and trade is written out in the answer, as for a bank statement's rows.
  BATCH_TOKEN_LIMIT = 3_000
  TRADE_TYPES = %w[buy sell dividend interest fee].freeze

  HOLDING = {
    type: "object",
    properties: {
      name: NULLABLE_STRING, ticker: NULLABLE_STRING, isin: NULLABLE_STRING, quantity: NULLABLE_NUMBER,
      price: NULLABLE_NUMBER, market_value: NULLABLE_NUMBER, currency: NULLABLE_STRING, page: { type: %w[integer null] }
    },
    required: %w[name ticker isin quantity price market_value currency page],
    additionalProperties: false
  }.freeze

  TRADE = {
    type: "object",
    properties: {
      date: NULLABLE_STRING, type: { type: %w[string null], enum: TRADE_TYPES + [ nil ] }, name: NULLABLE_STRING,
      ticker: NULLABLE_STRING, isin: NULLABLE_STRING, quantity: NULLABLE_NUMBER, price: NULLABLE_NUMBER,
      amount: NULLABLE_NUMBER, page: { type: %w[integer null] }
    },
    required: %w[date type name ticker isin quantity price amount page],
    additionalProperties: false
  }.freeze

  schema({
    type: "object",
    properties: {
      institution_name: NULLABLE_STRING, account_name: NULLABLE_STRING, account_number: NULLABLE_STRING,
      currency: NULLABLE_STRING, statement_date: NULLABLE_STRING,
      total_value: NULLABLE_NUMBER, cash_balance: NULLABLE_NUMBER,
      holdings: { type: "array", items: HOLDING },
      trades: { type: "array", items: TRADE }
    },
    required: %w[institution_name account_name account_number currency statement_date total_value cash_balance holdings trades],
    additionalProperties: false
  }.freeze)

  aliases holdings: %w[positions], trades: %w[transactions activity]

  def batch_token_limit = BATCH_TOKEN_LIMIT

  # Positions listed again on a later page (a summary table, a continued table) are one position:
  # the last listing wins. A trade repeated across a batch boundary is kept once.
  def merge_values(values)
    raise Ai::Error::InvalidOutput, "no extraction answered" if values.empty?

    first = ->(key) { values.lazy.map { _1[key] }.find(&:present?) }
    last = ->(key) { values.reverse.lazy.map { _1[key] }.find { !_1.nil? && _1 != "" } }
    holdings = values.flat_map { Array(_1[:holdings]) }.select { _1[:quantity].present? || _1[:market_value].present? }
    {
      institution_name: first.(:institution_name), account_name: first.(:account_name),
      account_number: first.(:account_number), currency: first.(:currency),
      statement_date: last.(:statement_date), total_value: last.(:total_value), cash_balance: last.(:cash_balance),
      holdings: holdings.reverse.uniq { self.class.position_key(_1) }.reverse,
      trades: values.flat_map { Array(_1[:trades]) }.uniq { _1.except(:page) }
    }
  end

  def self.position_key(holding)
    (holding[:isin].presence || holding[:ticker].presence || holding[:name]).to_s.strip.upcase
  end
end
