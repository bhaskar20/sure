# The details a statement's extraction left out, read from the document's text: the
# statement's balances and period, the account's currency, institution, name, last four digits
# and subtype, and a card's terms. Only the fields asked for are in the schema, and the model
# answers null for anything the document doesn't print. PdfImport::Enricher checks every answer
# against the text before using it.
class Ai::Generations::FillStatementGaps < Ai::Generation
  feature :extract_pdf
  prompt "fill_statement_gaps"
  schema_name "statement_gaps"

  CARD_FIELDS = %w[available_credit minimum_payment apr annual_fee].freeze
  FIELDS = (%w[
    currency institution_name account_name account_last4 account_subtype period_start period_end
    opening_balance closing_balance payment_due_date
  ] + CARD_FIELDS).freeze

  NUMBER = { type: %w[number null] }.freeze
  STRING = { type: %w[string null] }.freeze

  # fields: the FIELDS to ask for; text: the document's text; known: what extraction already read,
  # as a hash the prompt shows as JSON; liability: true for a credit card statement.
  def initialize(fields:, text:, known:, liability:, family:)
    super(family:)
    @fields = fields.map(&:to_s) & FIELDS
    @text, @known, @liability = text, known, liability
  end

  def prompt_locals = { fields: @fields, text: @text, known: @known, liability: @liability }

  def schema
    types = {
      "currency" => STRING, "institution_name" => STRING, "account_name" => STRING, "account_last4" => STRING,
      "account_subtype" => { type: %w[string null], enum: Depository::SUBTYPES.keys + [ nil ] },
      "period_start" => STRING, "period_end" => STRING, "payment_due_date" => STRING,
      "opening_balance" => NUMBER, "closing_balance" => NUMBER
    }
    CARD_FIELDS.each { |field| types[field] = NUMBER }
    { type: "object", properties: types.slice(*@fields), required: @fields, additionalProperties: false }
  end
end
