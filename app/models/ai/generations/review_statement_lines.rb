# A second look at the statement lines the rules could not settle: ones read as money moving
# between the family's own accounts on thin evidence ("TRF TOP-UP TO PAYLAH!") and ones left
# unknown. For each, the model says whether the line looks like the family's own money moving
# or like spending/income with someone else, and when it is not sure, the question to put to the
# reviewer. It never decides: the answer is shown beside the line for the reviewer to confirm.
class Ai::Generations::ReviewStatementLines < Ai::Generation
  feature :extract_pdf
  prompt "review_statement_lines"
  schema_name "statement_line_reviews"
  batch :lines
  merge :reviews, by: :id
  required :id
  aliases id: %w[i index], verdict: %w[answer kind]

  VERDICTS = %w[own_money external unsure].freeze

  # lines: [{ id: Integer, text: String, direction: "out" | "in", amount: String, read_as: String }].
  def initialize(lines:, family:)
    super(family:)
    @lines = lines
  end

  def prompt_locals = { lines: items }

  def schema
    {
      type: "object",
      properties: {
        reviews: {
          type: "array",
          items: {
            type: "object",
            properties: { id: { type: "integer" }, verdict: { type: "string", enum: VERDICTS }, question: { type: %w[string null] } },
            required: %w[id verdict question],
            additionalProperties: false
          }
        }
      },
      required: %w[reviews],
      additionalProperties: false
    }
  end

  # An answer outside the verdicts is no answer: the line stays as the rules left it.
  def coerce(raw)
    super.tap { |value| value[:reviews] = value[:reviews].select { VERDICTS.include?(_1[:verdict]) } }
  end
end
