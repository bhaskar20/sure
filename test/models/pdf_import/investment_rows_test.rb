require "test_helper"

# An investment statement's reading as review rows: its new trades, and position adjustments
# where the account's holdings differ from the statement's.
class PdfImport::InvestmentRowsTest < ActiveSupport::TestCase
  setup do
    @account = accounts(:investment)
    @account.holdings.delete_all
    @account.holdings.create!(security: securities(:aapl), date: Date.new(2024, 3, 1), qty: 10, price: 100, amount: 1000, currency: "USD")
    @import = imports(:pdf)
    @import.update!(document_type: "investment_statement", date_format: "%Y-%m-%d")
  end

  test "lists the statement's trades and no adjustments before an account is chosen" do
    read(holdings: [ holding("AAPL", 15) ], trades: [ trade("2024-03-10", "buy", "AAPL", 2), trade("2024-03-15", "dividend", "AAPL", nil, amount: 12.5) ])

    rows = PdfImport::InvestmentRows.new(@import).attributes

    assert_equal %w[trade trade], rows.map { _1[:resource_type] }
    assert_equal %w[Buy Dividend], rows.map { _1[:entity_type] }
    assert_equal [ 2, 0 ], rows.map { _1[:qty].to_d }
    assert_equal "12.5", rows.last[:amount]
    assert_equal [ 1, 2 ], rows.map { _1[:source_row_number] }
  end

  test "adds an adjustment for the difference the trades don't explain, at the statement price" do
    @import.update!(account: @account)
    read(holdings: [ holding("AAPL", 15, price: 120) ], trades: [ trade("2024-03-10", "buy", "AAPL", 2) ])

    adjustment = PdfImport::InvestmentRows.new(@import).attributes.find { _1[:resource_type] == PdfImport::InvestmentRows::ADJUSTMENT }

    assert_equal "Buy", adjustment[:entity_type]
    assert_equal 3, adjustment[:qty].to_d, "10 held + 2 bought, 15 on the statement"
    assert_equal 120, adjustment[:price].to_d
    assert_equal "2024-03-31", adjustment[:date]
    assert_match "AAPL", adjustment[:name]
  end

  test "a position the account holds too many units of gets a sell adjustment" do
    @import.update!(account: @account)
    read(holdings: [ holding("AAPL", 7) ], trades: [])

    adjustment = PdfImport::InvestmentRows.new(@import).attributes.sole

    assert_equal "Sell", adjustment[:entity_type]
    assert_equal 3, adjustment[:qty].to_d
  end

  test "a position that already matches needs no adjustment, and a position with no ticker is left out" do
    @import.update!(account: @account)
    read(holdings: [ holding("AAPL", 10), holding(nil, 4) ], trades: [])

    assert_empty PdfImport::InvestmentRows.new(@import).attributes
  end

  test "a position found by ISIN is the listing the account holds, on its exchange" do
    @import.update!(account: @account)
    securities(:aapl).update!(exchange_operating_mic: "XNAS")
    read(holdings: [ holding(nil, 15).merge(listings: [ listing("APC", "XETR"), listing("AAPL", "XNAS") ]) ], trades: [])

    row = PdfImport::InvestmentRows.new(@import).attributes.sole

    assert_equal [ "AAPL", "XNAS", "5.0" ], row.values_at(:ticker, :exchange_operating_mic, :qty)
  end

  test "a position found by ISIN is left out while the account holds something the statement doesn't list" do
    @import.update!(account: @account)
    found = holding(nil, 4).merge(listings: [ listing("VWCE", "XETR") ])

    read(holdings: [ found ], trades: [])
    assert_empty PdfImport::InvestmentRows.new(@import).attributes, "AAPL here may be that security"

    read(holdings: [ holding("AAPL", 10), found ], trades: [])
    assert_equal %w[VWCE XETR], PdfImport::InvestmentRows.new(@import).attributes.sole.values_at(:ticker, :exchange_operating_mic)
  end

  test "a position found by ISIN takes the ticker the statement prints for it elsewhere" do
    @account.holdings.delete_all
    @import.update!(account: @account)
    found = holding(nil, 10).merge(listings: [ listing("VWCE", "XETR"), listing("VWRA", "XLON") ])

    read(holdings: [ found ], trades: [ trade("2024-03-10", "buy", "VWRA", 10) ])
    assert_equal [ "VWRA" ], tickers, "the trade already explains the position"

    read(holdings: [ holding("VWRA", 10), found ], trades: [])
    assert_equal [ "VWRA" ], tickers
  end

  test "a trade found by ISIN on a position since sold is the one the account recorded" do
    @import.update!(account: @account)
    @account.holdings.create!(security: securities(:aapl), date: Date.new(2024, 3, 20), qty: 0, price: 100, amount: 0, currency: "USD")
    @account.entries.create!(date: Date.new(2024, 3, 20), name: "Sell AAPL", amount: -1000, currency: "USD",
                             entryable: Trade.new(security: securities(:aapl), qty: -10, price: 100, currency: "USD"))

    read(holdings: [], trades: [ trade("2024-03-20", "sell", nil, 10).merge(listings: [ listing("APC", "XETR"), listing("AAPL", securities(:aapl).exchange_operating_mic) ]) ])

    assert_empty tickers
  end

  test "a held ticker on another exchange, or one that may be the same, takes no listing" do
    @import.update!(account: @account)
    securities(:aapl).update!(exchange_operating_mic: "XNAS")

    read(holdings: [ holding(nil, 15).merge(listings: [ listing("AAPL", "XETR") ]) ], trades: [])
    assert_empty tickers

    read(holdings: [ holding("AAPL", 10), holding(nil, 15).merge(listings: [ listing("AAPL.DE", "XETR") ]) ], trades: [])
    assert_empty tickers
  end

  test "a position found by ISIN is left out when the statement or account hints it is already there" do
    vwce = { listings: [ listing("VWCE", "XETR") ], isin: "IE00BK5BQT80", name: "World fund" }
    @account.holdings.delete_all
    @import.update!(account: @account)

    read(holdings: [ holding(nil, 10).merge(vwce) ], trades: [ trade("2024-03-10", "buy", nil, 10) ])
    assert_equal [ nil ], tickers, "a purchase that names no security may be this one"

    read(holdings: [ holding("VWRA", 10).merge(name: "World Fund"), holding(nil, 10).merge(vwce) ], trades: [])
    assert_equal [ "VWRA" ], tickers, "the same name"

    read(holdings: [ holding(nil, 10).merge(vwce) ], trades: [ trade("2024-03-10", "dividend", "VWCE", nil, amount: 5).merge(isin: "US0378331005") ])
    assert_equal [ "VWCE" ], tickers, "the ticker belongs to another ISIN here"

    @account.holdings.create!(security: securities(:aapl), date: Date.new(2024, 6, 1), qty: 10, price: 100, amount: 1000, currency: "USD")
    read(holdings: [ holding(nil, 10).merge(vwce) ], trades: [])
    assert_empty tickers, "first held after the statement"

    read(holdings: [ holding("VWRA", 12).merge(ticker_from_isin: true) ], trades: [])
    assert_empty tickers, "the account's holding isn't explained"
  end

  test "a position listed by ticker and again by ISIN is adjusted once" do
    @import.update!(account: @account)
    read(holdings: [ holding("AAPL", 15), holding(nil, 15).merge(listings: [ listing("AAPL", "XNAS") ]) ], trades: [])

    assert_equal 5, PdfImport::InvestmentRows.new(@import).attributes.sole[:qty].to_d

    read(holdings: [ holding("AAPL", 15), holding("AAPL", 15).merge(ticker_from_isin: true) ], trades: [])
    assert_equal 5, PdfImport::InvestmentRows.new(@import).attributes.sole[:qty].to_d
  end

  test "a trade the account already has is not listed again" do
    @import.update!(account: @account)
    entry = @account.entries.create!(date: Date.new(2024, 3, 10), name: "Buy AAPL", amount: 200, currency: "USD",
                                     entryable: Trade.new(security: securities(:aapl), qty: 2, price: 100, currency: "USD"))
    read(holdings: [], trades: [ trade("2024-03-10", "buy", "AAPL", 2) ])

    assert entry.persisted?
    assert_empty PdfImport::InvestmentRows.new(@import).attributes
  end

  test "a page the document doesn't have is dropped" do
    @import.update_columns(processing_progress: { "page_count" => 3 })
    pages = [ 3, 4, 0, 2**40, nil ]
    read(holdings: [], trades: pages.each_with_index.map { |page, i| trade("2024-03-1#{i}", "buy", "AAPL", 2).merge("page" => page) })

    assert_equal [ 3, nil, nil, nil, nil ], PdfImport::InvestmentRows.new(@import).attributes.first(5).pluck(:source_page)
  end

  private
    def tickers = PdfImport::InvestmentRows.new(@import).attributes.pluck(:ticker)

    def listing(ticker, mic) = { ticker:, exchange_operating_mic: mic }

    def read(holdings:, trades:)
      @import.update!(extracted_data: { "investment" => { "currency" => "USD", "statement_date" => "2024-03-31", "total_value" => 5000,
                                                          "holdings" => holdings, "trades" => trades } })
    end

    def holding(ticker, quantity, price: 100)
      { "name" => ticker || "Unlisted fund", "ticker" => ticker, "quantity" => quantity, "price" => price, "market_value" => quantity * price }
    end

    def trade(date, type, ticker, quantity, amount: nil)
      { "date" => date, "type" => type, "name" => ticker, "ticker" => ticker, "quantity" => quantity, "price" => 100,
        "amount" => amount || quantity * 100 }
    end
end
