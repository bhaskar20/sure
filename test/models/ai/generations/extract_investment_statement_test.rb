require "test_helper"

# An investment statement's positions, trades and balances, from every page.
class Ai::Generations::ExtractInvestmentStatementTest < ActiveSupport::TestCase
  ai_capsule!
  setup do
    use_ai_routes(extract_pdf: %w[gpu/qwen3-8b])
    @family = families(:dylan_family)
  end

  test "reads positions, trades and balances with today's instructions" do
    requests = stub_ai(:extract_pdf, returns: answer(holdings: [ holding("AAPL", 12) ], trades: [ trade("2024-03-04", "buy", "AAPL", 2) ]))

    result = generation([ Ai::PdfReading::Unit.text("Brokerage statement", page: 1) ]).call

    assert result.success?
    assert_equal "2024-03-31", result.value[:statement_date]
    assert_equal 5000.0, result.value[:total_value]
    assert_equal [ 12.0 ], result.value[:holdings].map { _1[:quantity] }
    assert_equal [ "buy" ], result.value[:trades].map { _1[:type] }
    assert_match "investment, brokerage, pension and retirement", requests.sole.instructions
    assert_match "--- Page 1 ---\nBrokerage statement", requests.sole.input
  end

  test "a position listed on two batches is one position, the later listing winning" do
    first = answer(holdings: [ holding("AAPL", 10), holding("MSFT", 3) ], trades: [ trade("2024-03-04", "buy", "AAPL", 2) ], total_value: nil)
    second = answer(holdings: [ holding("AAPL", 12) ], trades: [ trade("2024-03-04", "buy", "AAPL", 2).merge(page: 2) ])

    merged = generation([]).merge_values([ first, second ])

    assert_equal({ "MSFT" => 3, "AAPL" => 12 }, merged[:holdings].to_h { [ _1[:ticker], _1[:quantity] ] })
    assert_equal 1, merged[:trades].size, "a trade repeated across a batch boundary is kept once"
    assert_equal 5000.0, merged[:total_value], "the last batch that printed a total gives it"
  end

  test "an unknown trade type is dropped to nil, not kept as a label" do
    stub_ai(:extract_pdf, returns: answer(holdings: [], trades: [ trade("2024-03-04", "split", "AAPL", 2) ]))

    result = generation([ Ai::PdfReading::Unit.text("statement", page: 1) ]).call

    assert_nil result.value[:trades].sole[:type]
  end

  test "no batch answered is unusable" do
    assert_raises(Ai::Error::InvalidOutput) { generation([]).merge_values([]) }
  end

  private
    def generation(units) = Ai::Generations::ExtractInvestmentStatement.new(units:, file: DocumentFile.new("%PDF"), family: @family)

    def answer(holdings:, trades:, total_value: 5000.0)
      { institution_name: "Broker", account_name: "Brokerage", account_number: "••1234", currency: "USD",
        statement_date: "2024-03-31", total_value:, cash_balance: 100.0, holdings:, trades: }
    end

    def holding(ticker, quantity)
      { name: ticker, ticker:, isin: nil, quantity:, price: 100.0, market_value: quantity * 100.0, currency: nil, page: 1 }
    end

    def trade(date, type, ticker, quantity)
      { date:, type:, name: ticker, ticker:, isin: nil, quantity:, price: 100.0, amount: quantity * 100.0, page: 1 }
    end
end
