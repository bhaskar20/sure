# The values of CSV rows that don't follow the rest of their file: a date written another way, an
# amount in a neighbouring column. Rows are batched and matched back by their number in the file.
# Import::RowFill checks each answer against the row before using it.
class Ai::Generations::FillCsvRows < Ai::Generation
  feature :extract_pdf
  prompt "fill_csv_rows"
  schema_name "csv_rows"
  batch :rows
  merge :rows, by: :id
  required :id
  aliases id: %w[row index]
  blank_item { _1.except(:id, :direction).values.all?(&:nil?) }

  MAX_ROW_CHARS = 1_000
  SIGNS = %w[inflows_positive inflows_negative custom_column split_columns].freeze

  # rows: [{ id: Integer, cells: [[header, value]] }]; fields: date, amount or price; columns: the
  # header mapped to each field; signs: how money in and out is shown (SIGNS), nil for trades;
  # type_value: with a type column, the value naming one direction and that direction.
  def initialize(rows:, fields:, columns:, date_format:, signs:, family:, type_value: nil)
    super(family:)
    @rows, @fields, @columns, @date_format, @signs, @type_value = rows, fields, columns, date_format, signs, type_value
  end

  # Every row is answered with a line of its own, so this bounds a request's time too.
  def batch_token_limit = 2_000

  def prompt_locals
    { lines: items.map { "#{_1[:id]}: #{row_text(_1[:cells])}" }, fields: @fields, columns: @columns, date_format: @date_format, signs: @signs, type_value: @type_value }
  end

  def schema
    values = { id: { type: "integer" } }
    values[:date] = { type: %w[string null] }
    (@fields - %w[date]).each { values[_1.to_sym] = { type: %w[number null] } }
    values[:direction] = { type: %w[string null], enum: [ "in", "out", nil ] } if @fields.include?("amount")

    {
      type: "object",
      properties: {
        rows: { type: "array", items: { type: "object", properties: values, required: values.keys.map(&:to_s), additionalProperties: false } }
      },
      required: %w[rows],
      additionalProperties: false
    }
  end

  private
    def row_text(cells)
      cells.map { |header, value| "#{header.to_s.squish}=#{value.to_s.squish}" }.join(" | ").truncate(MAX_ROW_CHARS)
    end
end
