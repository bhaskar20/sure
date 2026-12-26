# What an uploaded CSV's columns mean, read from its first lines: which line holds the headers,
# which header is each field the import needs, and how dates, numbers and signs are written.
# Exports are rarely documented or standard, so nothing is assumed from the header names alone.
# Import::ColumnInference checks the answer against the file before it configures anything.
class Ai::Generations::InferCsvColumns < Ai::Generation
  feature :extract_pdf
  prompt "infer_csv_columns"
  schema_name "csv_columns"

  AMOUNT_SIGNS = %w[inflows_positive inflows_negative type_column split_columns].freeze
  DATE_FORMATS = (Family::DATE_FORMATS + Import::CSV_ONLY_DATE_FORMATS).map(&:last).freeze
  NULLABLE = { type: %w[string null] }.freeze

  # lines: the file's first lines, as written; fields: the ones this import type uses.
  def initialize(lines:, fields:, kind:, family:, user: nil)
    super(family:, user:)
    @lines, @fields, @kind = lines, fields, kind
  end

  # Only the fields asked about: Anthropic's structured outputs take at most 16 nullable
  # properties, which every field at once would pass.
  def schema
    {
      type: "object",
      properties: {
        header_line: { type: "integer", minimum: 1 },
        columns: {
          type: "object",
          properties: @fields.keys.to_h { [ _1.to_sym, NULLABLE ] },
          required: @fields.keys,
          additionalProperties: false
        },
        date_format: { type: %w[string null], enum: DATE_FORMATS + [ nil ] },
        number_format: { type: %w[string null], enum: Import::NUMBER_FORMATS.keys + [ nil ] },
        amount_sign: { type: %w[string null], enum: AMOUNT_SIGNS + [ nil ] },
        inflow_value: NULLABLE,
        confidence: { type: "number", minimum: 0, maximum: 1 }
      },
      required: %w[header_line columns date_format number_format amount_sign inflow_value confidence],
      additionalProperties: false
    }
  end

  def arguments = { lines: @lines, fields: @fields, kind: @kind }

  def prompt_locals = { lines: @lines, fields: @fields, kind: @kind, date_formats: DATE_FORMATS }
end
