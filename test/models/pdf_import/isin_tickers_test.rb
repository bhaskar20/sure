require "test_helper"

# Tickers for a statement's positions and trades that print only an ISIN.
class PdfImport::IsinTickersTest < ActiveSupport::TestCase
  APPLE = "US0378331005"
  WORLD_FUND = "IE00BK5BQT80"

  setup { @import = imports(:pdf) }

  test "an ISIN takes the ticker and exchange a provider lists it under, in the statement's currency" do
    finds(WORLD_FUND, result("VWRA", "XLON", isin: WORLD_FUND, currency: "USD"), result("VWCE", "XETR", isin: WORLD_FUND, currency: "EUR"), result("OTHER", "XNYS"))

    data = fill(holdings: [ { "isin" => "ie00 bk5b qt80", "ticker" => nil, "quantity" => 4 } ], trades: [ { "isin" => WORLD_FUND, "ticker" => "" } ])

    assert_equal %w[VWCE XETR], data["holdings"].sole.values_at("ticker", "exchange_operating_mic")
    assert_equal 4, data["holdings"].sole["quantity"]
    assert_equal "VWCE", data["trades"].sole["ticker"]
  end

  test "an answer without ISINs counts only when it names one ticker" do
    finds(WORLD_FUND, result("VWCE", "XETR"), result("VWCE", "XMIL"))
    assert_equal "VWCE", fill(holdings: [ { "isin" => WORLD_FUND } ])["holdings"].sole["ticker"]

    finds(WORLD_FUND, result("VWCE", "XETR"), result("VWRA", "XLON"))
    assert_nil fill(holdings: [ { "isin" => WORLD_FUND } ])["holdings"].sole["ticker"]

    finds(WORLD_FUND, result("AAPL", "XNAS", isin: APPLE))
    assert_nil fill(holdings: [ { "isin" => WORLD_FUND } ])["holdings"].sole["ticker"], "a result for another ISIN isn't this security"
  end

  test "the statement's own ticker is kept, and used for its other rows, without a search" do
    Security.expects(:search_provider).never

    data = fill(holdings: [ { "isin" => APPLE, "ticker" => "AAPL" }, { "isin" => "NOT-AN-ISIN", "ticker" => nil } ], trades: [ { "isin" => APPLE, "ticker" => nil } ])

    assert_equal [ "AAPL", nil ], data["holdings"].map { _1["ticker"] }
    assert_equal "AAPL", data["trades"].sole["ticker"]
  end

  test "looks up a bounded number of ISINs" do
    stub_const(PdfImport::IsinTickers, :MAX_LOOKUPS, 1) do
      Security.expects(:search_provider).once.returns([])
      DebugLogEntry.expects(:capture).once

      fill(holdings: [ { "isin" => APPLE }, { "isin" => WORLD_FUND } ])
    end
  end

  test "a found ticker and its exchange reach the review rows" do
    finds(WORLD_FUND, result("VWCE", "XETR", isin: WORLD_FUND))
    account = accounts(:investment)
    @import.update!(document_type: "investment_statement", date_format: "%Y-%m-%d", account:)
    data = fill(holdings: [ { "isin" => WORLD_FUND, "ticker" => nil, "name" => "World fund", "quantity" => 4, "price" => 10 } ])
    @import.update!(extracted_data: { "investment" => data.merge("statement_date" => "2024-03-31") })

    row = PdfImport::InvestmentRows.new(@import).attributes.sole

    assert_equal %w[VWCE XETR], row.values_at(:ticker, :exchange_operating_mic)
  end

  private
    def fill(holdings: [], trades: [])
      PdfImport::IsinTickers.new(@import).fill("currency" => "EUR", "holdings" => holdings, "trades" => trades)
    end

    def finds(isin, *results)
      Security.stubs(:search_provider).with(isin).returns(results)
    end

    def result(ticker, mic, isin: nil, currency: nil)
      Security.new(ticker:, exchange_operating_mic: mic).tap { _1.assign_attributes(search_isin: isin, search_currency: currency) }
    end
end
