require "test_helper"

# Tickers for a statement's positions and trades that print only an ISIN.
class PdfImport::IsinTickersTest < ActiveSupport::TestCase
  APPLE = "US0378331005"
  WORLD_FUND = "IE00BK5BQT80"

  setup { @import = imports(:pdf) }

  test "an ISIN takes the ticker and exchange a provider lists it under, in the statement's currency" do
    finds(WORLD_FUND, result("VWRA", "XLON", isin: WORLD_FUND, currency: "USD"), result("VWCE", "XETR", isin: WORLD_FUND, currency: "EUR"), result("OTHER", "XNYS"))

    data = fill(holdings: [ { "isin" => "ie00 bk5b qt80", "ticker" => nil, "quantity" => 4 } ], trades: [ { "isin" => WORLD_FUND, "ticker" => "" } ])

    assert_equal [ %w[VWCE XETR], %w[VWRA XLON] ], data["holdings"].sole["listings"].map(&:values)
    assert_equal 4, data["holdings"].sole["quantity"]
    assert_equal "VWCE", data["trades"].sole["listings"].first["ticker"]
  end

  test "a position in another currency than the statement's takes the listing in its own" do
    finds(APPLE, result("APC", "XETR", isin: APPLE, currency: "EUR"), result("AAPL", "XNAS", isin: APPLE, currency: "USD"))

    assert_equal "AAPL", first_ticker(fill(holdings: [ { "isin" => APPLE, "currency" => "USD" } ]))
  end

  test "an answer without ISINs counts only when it names one ticker" do
    finds(WORLD_FUND, result("VWCE", "XETR"), result("VWCE", "XMIL"))
    assert_equal "VWCE", first_ticker(fill(holdings: [ { "isin" => WORLD_FUND } ]))

    finds(WORLD_FUND, result("VWCE", "XETR"), result("VWRA", "XLON"))
    assert_nil first_ticker(fill(holdings: [ { "isin" => WORLD_FUND } ]))

    finds(WORLD_FUND, result("AAPL", "XNAS", isin: APPLE))
    assert_nil first_ticker(fill(holdings: [ { "isin" => WORLD_FUND } ])), "a result for another ISIN isn't this security"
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

  private
    def first_ticker(data) = data["holdings"].sole["listings"]&.first&.fetch("ticker")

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
