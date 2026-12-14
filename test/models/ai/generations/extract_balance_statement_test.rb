require "test_helper"

# A loan statement's balance and terms, or a property valuation's value.
class Ai::Generations::ExtractBalanceStatementTest < ActiveSupport::TestCase
  ai_capsule!
  setup do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])
    @family = families(:dylan_family)
  end

  test "reads the balance, its date and the loan's terms with today's instructions" do
    requests = stub_ai(:extract_pdf, returns: answer)

    result = generation([ Ai::PdfReading::Unit.text("Mortgage statement", page: 1) ]).call

    assert result.success?
    assert_equal 245_000.0, result.value[:balance]
    assert_equal "2024-03-31", result.value[:statement_date]
    assert_equal "mortgage", result.value[:loan_type]
    assert_match "loan and mortgage statements and property valuations", requests.sole.instructions
  end

  test "each field comes from the first batch that printed it" do
    merged = generation([]).merge_values([ answer.merge(balance: nil, interest_rate: 6.0), answer.merge(interest_rate: 7.0) ])

    assert_equal 245_000.0, merged[:balance]
    assert_equal 6.0, merged[:interest_rate]
  end

  test "a loan type Sure doesn't know is dropped" do
    stub_ai(:extract_pdf, returns: answer.merge(loan_type: "boat"))

    assert_nil generation([ Ai::PdfReading::Unit.text("statement", page: 1) ]).call.value[:loan_type]
  end

  private
    def generation(units) = Ai::Generations::ExtractBalanceStatement.new(units:, file: DocumentFile.new("%PDF"), family: @family)

    def answer
      { institution_name: "Lender", account_name: "Home loan", account_number: "••9876", currency: "USD", statement_date: "2024-03-31",
        balance: 245_000.0, interest_rate: 6.25, rate_type: "fixed", loan_type: "mortgage", original_amount: 300_000.0,
        payment_amount: 1850.0, payment_due_date: "2024-04-15", page: 1 }
    end
end
