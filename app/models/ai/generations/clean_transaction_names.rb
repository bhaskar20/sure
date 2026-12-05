# A readable name for each transaction a statement prints as bank text
# ("TRF TOP-UP TO PAYLAH! : 93415445 TF58..." becomes "PayLah! top-up"). Rows are batched by the
# model's batch size and token budget and matched back by their id, the row's index in the
# statement.
class Ai::Generations::CleanTransactionNames < Ai::Generation
  feature :extract_pdf
  prompt "clean_transaction_names"
  schema_name "transaction_names"
  batch :rows
  merge :names, by: :id
  required :id
  aliases id: %w[i index]
  blank_item { _1[:name].blank? }

  # rows: [{ id: Integer, name: String }].
  def initialize(rows:, family:)
    super(family:)
    @rows = rows
  end

  def prompt_locals = { rows: items }

  def schema
    {
      type: "object",
      properties: {
        names: {
          type: "array",
          items: {
            type: "object",
            properties: { id: { type: "integer" }, name: { type: %w[string null] } },
            required: %w[id name],
            additionalProperties: false
          }
        }
      },
      required: %w[names],
      additionalProperties: false
    }
  end
end
