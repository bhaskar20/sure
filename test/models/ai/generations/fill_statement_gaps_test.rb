require "test_helper"

class Ai::Generations::FillStatementGapsTest < ActiveSupport::TestCase
  ai_capsule!

  setup do
    use_ai_routes
    @family = families(:dylan_family)
  end

  def generation(fields: %w[currency account_name closing_balance], liability: false)
    Ai::Generations::FillStatementGaps.new(fields:, text: "Statement of account", known: { "transaction_count" => 2 },
                                           liability:, family: @family)
  end

  test "the schema asks only for the fields given, every one required" do
    schema = generation(fields: %w[account_name opening_balance not_a_field]).schema

    assert_equal %w[account_name opening_balance], schema[:properties].keys
    assert_equal %w[account_name opening_balance], schema[:required]
    assert_equal false, schema[:additionalProperties]
  end

  test "answers are coerced: numbers from strings, a subtype Sure doesn't know becomes nil" do
    value = generation(fields: %w[closing_balance account_subtype]).coerce({ "closing_balance" => "1234.5", "account_subtype" => "brokerage" })

    assert_equal({ closing_balance: 1234.5, account_subtype: nil }, value)
  end

  test "an all-null answer is valid, an empty one is not" do
    assert_equal({ account_name: nil }, generation(fields: %w[account_name]).coerce({ "account_name" => nil }))
    assert_raises(Ai::Error::InvalidOutput) { generation(fields: %w[account_name]).coerce({}) }
  end

  test "it runs on extract_pdf with the document text and the known details in the prompt" do
    requests = stub_ai(:extract_pdf, returns: { currency: "SGD", account_name: "Multiplier Account", closing_balance: 10.0 })

    value = generation(liability: true).call!

    assert_equal "Multiplier Account", value[:account_name]
    request = requests.sole
    assert_equal "statement_gaps", request.schema_name
    assert_includes request.input, "Fields to report: currency, account_name, closing_balance"
    assert_includes request.input, %("transaction_count":2)
    assert_includes request.input, "Statement of account"
    assert_includes request.instructions, "credit card statement"
  end
end
